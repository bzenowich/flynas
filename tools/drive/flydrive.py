#!/usr/bin/env python3
"""flydrive.py: command-line client for FlyNAS Drive (/drive/v1,
docs/drive-api.md). Stdlib only; chunking and hashing use the server's own
C code through tools/drive/drivelib.py (built with cc on first use).

  flydrive.py [--base URL] [--token T | --cookie C] COMMAND ...

  ls [-r] [-l] PATH              list a folder (-r recursive, -l long)
  put [--overwrite] [-j N] LOCAL... REMOTE_DIR
                                 upload files/trees into REMOTE_DIR; only
                                 chunks the server lacks are sent; with
                                 --overwrite, existing files get a new
                                 version (identical content: none)
  get REMOTE [LOCAL]             download a file or a folder tree
  mv SRC DST                     rename/move (DST is the full new path)
  rm PATH...                     move to the trash
  mkdir [-p] PATH
  sync-down [--watch] REMOTE LOCAL_DIR
                                 mirror a remote folder into LOCAL_DIR
                                 (state in LOCAL_DIR/.flydrive-sync.json):
                                 first a full listing, later only the
                                 change feed; changed files fetch only the
                                 chunks the local copy lacks; --watch
                                 keeps following with long-polls

The base URL and credentials also come from $FLYDRIVE_BASE and
$FLYDRIVE_TOKEN (a personal access token, `fdt_...`, from the Drive
settings page) or $FLYDRIVE_COOKIE (a FlyNAS session; tests).
"""
import argparse, json, os, sys, time, urllib.parse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drivelib as dl
from drivelib import ApiError

STATE = ".flydrive-sync.json"


def human(n):
    for u in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or u == "TiB":
            return ("%d %s" % (n, u)) if u == "B" else ("%.1f %s" % (n, u))
        n /= 1024.0


def rjoin(d, name):
    return (d.rstrip("/") or "") + "/" + name


def client(a):
    base = a.base or os.environ.get("FLYDRIVE_BASE")
    if not base:
        sys.exit("flydrive: no --base / $FLYDRIVE_BASE")
    tok = a.token or os.environ.get("FLYDRIVE_TOKEN")
    cookie = a.cookie or os.environ.get("FLYDRIVE_COOKIE")
    if not tok and not cookie:
        sys.exit("flydrive: no --token / $FLYDRIVE_TOKEN")
    return dl.Client(base, token=tok, cookie=cookie)


# ------------------------------------------------------------------ ls
def cmd_ls(c, a):
    es, _ = c.list_all(a.path, recursive=a.r)
    for e in es:
        name = e["path"] if a.r else e["name"]
        if e["tag"] == "folder":
            name += "/"
        if a.l:
            t = time.strftime("%Y-%m-%d %H:%M", time.localtime(e.get("mtime", e["server_modified"]) / 1000))
            size = "-" if e["tag"] == "folder" else str(e["size"])
            print("%12s  %s  %s" % (size, t, name))
        else:
            print(name)
    return 0


# ------------------------------------------------------------------ put
def walk(local, remote_dir):
    """Yield (local file, remote path) and (None, remote folder) for empty dirs."""
    local = os.path.abspath(local)
    base = os.path.basename(local.rstrip("/"))
    if os.path.isfile(local):
        yield local, rjoin(remote_dir, base)
        return
    top = rjoin(remote_dir, base)
    for root, dirs, files in os.walk(local):
        dirs.sort()
        rel = os.path.relpath(root, local)
        rdir = top if rel == "." else rjoin(top, rel.replace(os.sep, "/"))
        if not files and not dirs:
            yield None, rdir
        for f in sorted(files):
            p = os.path.join(root, f)
            if os.path.isfile(p) and not os.path.islink(p):
                yield p, rjoin(rdir, f)


def cmd_put(c, a):
    items = []
    for l in a.local:
        if not os.path.exists(l):
            sys.exit("flydrive: %s: no such file or directory" % l)
        items += list(walk(l, a.remote))
    folders = [r for l, r in items if l is None]
    files = [(l, r) for l, r in items if l is not None]
    for r in folders:
        c.post("files/create_folder", {"path": r, "parents": True})
    t0, total, n_err = time.time(), 0, 0
    c.sent = 0
    batch = []

    def flush():
        nonlocal n_err
        if not batch:
            return
        res = c.upload(batch, parallel=a.j)
        for f, r in zip(batch, res):
            if not r or r.get("tag") != "ok":
                n_err += 1
                e = (r or {}).get("error", {})
                print("error: %s: %s %s" % (f["path"], e.get("tag"), e.get("message", "")), file=sys.stderr)
            elif a.v:
                print(r["entry"]["path"])
        batch.clear()

    for l, r in files:
        st = os.stat(l)
        total += st.st_size
        batch.append({"path": r, "src": l, "mtime": int(st.st_mtime * 1000),
                      "mode": "overwrite" if a.overwrite else "add", "chunks": dl.chunk_file(l)})
        if len(batch) >= 1000 or sum(sum(n for _, n in f["chunks"]) for f in batch) > (1 << 30):
            flush()
    flush()
    dt = time.time() - t0
    print("%d files, %s, sent %s in %.1f s%s" % (len(files), human(total), human(c.sent), dt,
                                                 (", %d errors" % n_err) if n_err else ""))
    return 1 if n_err else 0


# ------------------------------------------------------------------ get
def fetch(c, e, dest, old=None):
    """Download entry e to dest (atomically). With old (a local file that
    may share chunks), fetch the manifest and only the missing chunks.
    Returns bytes transferred."""
    tmp = dest + ".flydrive-part"
    d = os.path.dirname(dest)
    if d:
        os.makedirs(d, exist_ok=True)
    got = 0
    if old and os.path.isfile(old) and e["size"] > 4 * dl.MAX:
        have = {}
        off = 0
        for h, n in dl.chunk_file(old):
            have.setdefault(h, (off, n))
            off += n
        m = c.post("files/get_manifest", {"id": e["id"], "rev": e["rev"]})
        with open(tmp, "wb") as out, open(old, "rb") as src:
            for h, n in m["chunks"]:
                if h in have:
                    src.seek(have[h][0])
                    out.write(src.read(n))
                else:
                    r, data = c.raw("GET", "/drive/v1/chunks/" + h)
                    if r.status != 200 or dl.blake3_hex(data) != h:
                        raise ApiError(r.status, data)
                    out.write(data)
                    got += len(data)
    else:
        q = urllib.parse.urlencode({"id": e["id"], "rev": e["rev"]})
        r, _ = c.raw("GET", "/drive/v1/files/content?" + q, stream=True)
        if r.status != 200:
            raise ApiError(r.status, r.read())
        ch = dl.Chunker()
        hs = []
        with open(tmp, "wb") as out:
            while True:
                b = r.read(1 << 20)
                if not b:
                    break
                out.write(b)
                hs += ch.feed(b)
                got += len(b)
        hs += ch.finish()
        if dl.manifest_hash(hs) != e["content_hash"]:
            os.unlink(tmp)
            raise RuntimeError("%s: content hash mismatch" % e["path"])
    if e.get("mtime"):
        os.utime(tmp, (time.time(), e["mtime"] / 1000))
    os.replace(tmp, dest)
    return got


def cmd_get(c, a):
    e = c.meta(a.remote)
    t0 = time.time()
    if e["tag"] == "file":
        dest = a.local or e["name"]
        if os.path.isdir(dest):
            dest = os.path.join(dest, e["name"])
        n = fetch(c, e, dest)
        print("%s: %s in %.1f s" % (dest, human(n), time.time() - t0))
        return 0
    top = a.local or (e["name"] or "drive")
    es, _ = c.list_all(e["path"], recursive=True)
    total = 0
    os.makedirs(top, exist_ok=True)
    for x in es:
        rel = x["path"][len(e["path"]):].lstrip("/")
        p = os.path.join(top, *rel.split("/"))
        if x["tag"] == "folder":
            os.makedirs(p, exist_ok=True)
        else:
            total += fetch(c, x, p)
    print("%s: %d entries, %s in %.1f s" % (top, len(es), human(total), time.time() - t0))
    return 0


# ------------------------------------------------------------------ small commands
def cmd_mv(c, a):
    print(c.post("files/move", {"from_path": a.src, "to_path": a.dst})["path"])
    return 0


def cmd_rm(c, a):
    r = c.post("files/delete_batch", {"entries": [{"path": p} for p in a.paths]})
    bad = 0
    for p, x in zip(a.paths, r["entries"]):
        if x["tag"] != "ok":
            bad += 1
            print("error: %s: %s" % (p, x["error"]["tag"]), file=sys.stderr)
    return 1 if bad else 0


def cmd_mkdir(c, a):
    print(c.post("files/create_folder", {"path": a.path, "parents": a.p})["path"])
    return 0


# ------------------------------------------------------------------ sync-down
class Sync:
    """Mirror of one remote folder. State: cursor + {id: {path, rev, tag}}."""

    def __init__(self, c, remote, local):
        self.c, self.remote, self.local = c, remote.rstrip("/") or "/", os.path.abspath(local)
        self.sf = os.path.join(self.local, STATE)
        self.st = {"remote": self.remote, "cursor": None, "nodes": {}}
        if os.path.exists(self.sf):
            st = json.load(open(self.sf))
            if st.get("remote") == self.remote:
                self.st = st
        self.bytes = self.files = 0

    def save(self):
        tmp = self.sf + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.st, f)
        os.replace(tmp, self.sf)

    def lpath(self, rpath):
        rel = rpath[len(self.remote):].lstrip("/") if self.remote != "/" else rpath.lstrip("/")
        return os.path.join(self.local, *rel.split("/")) if rel else self.local

    def remove(self, nid):
        old = self.st["nodes"].pop(nid, None)
        if not old:
            return
        p = self.lpath(old["path"])
        if old["tag"] == "folder":
            for k, v in list(self.st["nodes"].items()):
                if v["path"].startswith(old["path"] + "/"):
                    self.st["nodes"].pop(k)
            if os.path.isdir(p):
                for root, dirs, files in os.walk(p, topdown=False):
                    for f in files:
                        os.unlink(os.path.join(root, f))
                    for d in dirs:
                        os.rmdir(os.path.join(root, d))
                os.rmdir(p)
        elif os.path.isfile(p):
            os.unlink(p)

    def apply(self, e):
        nid = e["id"]
        if e["tag"] == "deleted":
            self.remove(nid)
            return
        if e["path"] == self.remote:
            return
        old = self.st["nodes"].get(nid)
        p = self.lpath(e["path"])
        if old and old["path"] != e["path"]:
            op = self.lpath(old["path"])
            if os.path.exists(op) and not os.path.exists(p):
                os.makedirs(os.path.dirname(p), exist_ok=True)
                os.replace(op, p)
                if old["tag"] == "folder":     # children moved with it
                    pre = old["path"] + "/"
                    for v in self.st["nodes"].values():
                        if v["path"].startswith(pre):
                            v["path"] = e["path"] + "/" + v["path"][len(pre):]
            else:
                self.remove(nid)
                old = None
        if e["tag"] == "folder":
            os.makedirs(p, exist_ok=True)
        elif not old or old.get("rev") != e["rev"] or not os.path.isfile(p):
            self.bytes += fetch(self.c, e, p, old=p if os.path.isfile(p) else None)
            self.files += 1
        self.st["nodes"][nid] = {"path": e["path"], "rev": e.get("rev"), "tag": e["tag"]}

    def full(self):
        os.makedirs(self.local, exist_ok=True)
        es, cur = self.c.list_all(self.remote, recursive=True)
        seen = set()
        for e in es:
            self.apply(e)
            seen.add(e["id"])
        for nid in [k for k in self.st["nodes"] if k not in seen]:
            self.remove(nid)
        self.st["cursor"] = cur
        self.save()

    def incremental(self):
        cur = self.st["cursor"]
        while True:
            r = self.c.post("files/list/continue", {"cursor": cur})
            for e in r["entries"]:
                self.apply(e)
            cur = r["cursor"]
            if not r["has_more"]:
                break
        self.st["cursor"] = cur
        self.save()

    def run(self):
        if self.st["cursor"]:
            try:
                self.incremental()
                return
            except ApiError as e:
                if e.tag != "cursor_reset":
                    raise
        self.full()


def cmd_sync_down(c, a):
    s = Sync(c, a.remote, a.local)
    while True:
        t0 = time.time()
        s.bytes = s.files = 0
        s.run()
        print("sync %s -> %s: %d files fetched, %s in %.1f s" % (s.remote, s.local, s.files, human(s.bytes),
                                                                  time.time() - t0))
        if not a.watch:
            return 0
        while True:
            q = urllib.parse.urlencode({"cursor": s.st["cursor"], "timeout": 120})
            r = c.get_json("/drive/v1/changes/longpoll?" + q)
            if r.get("backoff"):
                time.sleep(r["backoff"])
            if r.get("changes"):
                break


def main(argv=None):
    ap = argparse.ArgumentParser(prog="flydrive", description="FlyNAS Drive client")
    ap.add_argument("--base")
    ap.add_argument("--token")
    ap.add_argument("--cookie")
    sp = ap.add_subparsers(dest="cmd", required=True)
    p = sp.add_parser("ls"); p.add_argument("-r", action="store_true"); p.add_argument("-l", action="store_true")
    p.add_argument("path", nargs="?", default="/")
    p = sp.add_parser("put"); p.add_argument("--overwrite", action="store_true"); p.add_argument("-j", type=int, default=4)
    p.add_argument("-v", action="store_true"); p.add_argument("local", nargs="+"); p.add_argument("remote")
    p = sp.add_parser("get"); p.add_argument("remote"); p.add_argument("local", nargs="?")
    p = sp.add_parser("mv"); p.add_argument("src"); p.add_argument("dst")
    p = sp.add_parser("rm"); p.add_argument("paths", nargs="+")
    p = sp.add_parser("mkdir"); p.add_argument("-p", action="store_true"); p.add_argument("path")
    p = sp.add_parser("sync-down"); p.add_argument("--watch", action="store_true"); p.add_argument("remote")
    p.add_argument("local")
    a = ap.parse_args(argv)
    c = client(a)
    try:
        return {"ls": cmd_ls, "put": cmd_put, "get": cmd_get, "mv": cmd_mv, "rm": cmd_rm, "mkdir": cmd_mkdir,
                "sync-down": cmd_sync_down}[a.cmd](c, a)
    except ApiError as e:
        print("flydrive: %s" % e, file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
