#!/usr/bin/env python3
"""test_api.py: the /drive/v1 contract test (docs/drive-api.md), every
endpoint and every error tag the server can produce from outside.

  test_api.py BASE COOKIE_A COOKIE_B [--remote h2dev|pi] [--only NAME,...]

COOKIE_A and COOKIE_B are sessions of two throwaway users (test-api.sh
makes them with mksession.sh DRIVE_USER=...). User A's drive is wiped at
the start. --remote enables the checks that need database access on the
target (quota, chunk-row counts for dedup) through remote.sh.
"""
import argparse, base64, io, json, os, random, subprocess, sys, threading, time, urllib.parse, zipfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drivelib as dl
from drivelib import ApiError

HERE = os.path.dirname(os.path.abspath(__file__))
PASS = FAIL = 0
FAILED = []
A = B = None          # clients for users A and B
REMOTE = None
# the target's drive.db: root from conf/drive.conf (drive/config.lua), as sh
DDB = ('$(R=$(sed -n "s/^ *root *= *//p" /usr/local/flynas/conf/drive.conf 2>/dev/null); '
       'echo "${R:-/var/db/flynas-drive}")/drive.db')


def check(cond, msg):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("PASS " + msg)
    else:
        FAIL += 1
        FAILED.append(msg)
        print("FAIL " + msg)
    return cond


def err(fn, *a, **k):
    """Run fn; return the ApiError (status, tag) or (None, result)."""
    try:
        return (None, fn(*a, **k))
    except ApiError as e:
        return (e.status, e.tag)


def expect(status, tag, msg, fn, *a, **k):
    got = err(fn, *a, **k)
    return check(got == (status, tag), "%s -> %s %s (%s)" % (msg, status, tag, got[0] and got or "ok"))


SALT = random.getrandbits(48)     # fresh content every run: held chunks persist (§4.3)


def rnd(n, seed=None):
    r = random.Random(None if seed is None else seed * 1000003 + SALT)
    return r.randbytes(n)


def sql(q):
    """Run a query on the target's drive.db as www; returns stdout."""
    if not REMOTE:
        return None
    q = q.replace('"', '\\"')
    p = subprocess.run(["sh", os.path.join(HERE, "remote.sh"), REMOTE], capture_output=True, text=True,
                       input="su -m www -c \"sqlite3 -cmd '.timeout 5000' %s \\\"%s\\\"\"\n" % (DDB, q))
    return p.stdout.strip()


def raw_post(c, ep, body, headers=None, auth=True):
    h = {"Content-Type": "application/json"}
    h.update(headers or {})
    return c.raw("POST", "/drive/v1/" + ep, body, h, auth=auth)


def up(c, path, data, **kw):
    """Upload one file (negotiated); returns the finish result."""
    f = dict(path=path, src=data, mtime=kw.pop("mtime", 1764583200000))
    f.update(kw)
    return c.upload([f])[0]


def up_entry(c, path, data, **kw):
    r = up(c, path, data, **kw)
    assert r and r.get("tag") == "ok", r
    return r["entry"]


def wipe(c):
    es, _ = c.list_all("/")
    if es:
        c.post("files/delete_batch", {"entries": [{"id": e["id"]} for e in es]})
    c.post("files/empty_trash", {})


# ---------------------------------------------------------------- tests
def t_auth():
    anon = A.clone()
    anon.cookie = anon.csrf = None
    r, d = anon.raw("GET", "/drive/v1/session")
    check(r.status == 401 and json.loads(d)["error"]["tag"] == "unauthorized", "session without cookie -> 401")
    r, d = raw_post(anon, "files/list", b'{"path":"/"}')
    check(r.status == 401, "files/list without auth -> 401")
    bad = A.clone()
    bad.cookie, bad.csrf = "0" * 64, None
    r, d = bad.raw("GET", "/drive/v1/session")
    check(r.status == 401, "unknown session cookie -> 401")
    s = A.get_json("/drive/v1/session")
    check(s["user"]["username"] and isinstance(s["user"]["id"], int) and s["user"]["is_admin"] is False
          and len(s["csrf"]) >= 32, "GET session -> user + csrf")
    nocsrf = A.clone()
    nocsrf.csrf = None
    r, d = raw_post(nocsrf, "files/list", b'{"path":"/"}')
    check(r.status == 403 and json.loads(d)["error"]["tag"] == "csrf", "cookie POST without X-CSRF-Token -> 403 csrf")
    wrong = A.clone()
    wrong.csrf = "x" * 43
    r, d = raw_post(wrong, "files/list", b'{"path":"/"}')
    check(r.status == 403 and json.loads(d)["error"]["tag"] == "csrf", "wrong X-CSRF-Token -> 403 csrf")
    tok = A.clone()
    tok.token = "fdt_" + "A" * 43
    r, d = raw_post(tok, "files/list", b'{"path":"/"}')
    check(r.status == 401, "unknown bearer token -> 401")
    r, d = A.raw("GET", "/drive/v1/files/content?path=/nonexistent")
    check(r.status == 404, "cookie GET needs no CSRF (content -> 404 for a missing path)")


def t_tokens():
    r = A.post("tokens/create", {"name": "ro", "scopes": ["files.read"], "expires": None})
    check(r["token"].startswith("fdt_") and len(r["token"]) == 47 and r["id"].startswith("t:")
          and r["scopes"] == ["files.read"] and r["last_used"] is None, "tokens/create -> fdt_ token")
    ro = dl.Client(A_BASE, token=r["token"])
    check(isinstance(ro.post("files/list", {"path": "/"})["entries"], list), "read token can list")
    expect(403, "scope", "read token create_folder", ro.post, "files/create_folder", {"path": "/ro-x"})
    expect(403, "scope", "read token tokens/list", ro.post, "tokens/list", {})
    r2 = A.post("tokens/create", {"name": "admin", "scopes": ["tokens", "files.write"]})
    tk = dl.Client(A_BASE, token=r2["token"])
    lst = tk.post("tokens/list", {})["tokens"]
    check(any(t["id"] == r["id"] and t["name"] == "ro" and "token" not in t for t in lst),
          "tokens scope can list tokens (no secrets)")
    lst = A.post("tokens/list", {})["tokens"]
    check(any(t["id"] == r["id"] and t["last_used"] for t in lst), "last_used set after use")
    expect(403, "scope", "write-only token reads", tk.post, "files/list", {"path": "/"})
    check(tk.post("files/create_folder", {"path": "/tok-made"})["tag"] == "folder", "write token creates")
    A.post("tokens/revoke", {"id": r["id"]})
    expect(401, "unauthorized", "revoked token", ro.post, "files/list", {"path": "/"})
    expect(404, "not_found", "revoke unknown token", A.post, "tokens/revoke", {"id": "t:999999"})
    expect(400, "bad_request", "tokens/create bad scope", A.post, "tokens/create", {"name": "x", "scopes": ["root"]})
    srv_now = r2["created"]          # the server's clock (h2dev's lags the host's)
    expect(400, "bad_request", "tokens/create expires in the past", A.post, "tokens/create",
           {"name": "x", "scopes": ["files.read"], "expires": srv_now - 60000})
    e = A.post("tokens/create", {"name": "exp", "scopes": ["files.read"], "expires": srv_now + 3000})
    time.sleep(max(0.5, (e["expires"] - e["created"]) / 1000 + 0.5))
    expect(401, "unauthorized", "expired token", dl.Client(A_BASE, token=e["token"]).post, "files/list", {"path": "/"})
    # Bearer wins over the cookie: a read token + a valid cookie still cannot write
    r, d = raw_post(tk, "files/list", b'{"path":"/"}', {"Cookie": "flynas_session=" + A.cookie, "X-CSRF-Token": A.csrf})
    check(r.status == 403 and json.loads(d)["error"]["tag"] == "scope", "Authorization header judged alone (cookie ignored)")
    for t in (r2, e):
        A.post("tokens/revoke", {"id": t["id"]})
    A.post("files/delete", {"path": "/tok-made"})


def t_protocol():
    r, d = A.raw("POST", "/drive/v1/no/such/endpoint", b"{}", {"Content-Type": "application/json"})
    check(r.status == 404 and json.loads(d)["error"]["tag"] == "not_found", "unknown endpoint -> 404")
    r, d = A.raw("GET", "/drive/v1/files/list")
    check(r.status == 405 and json.loads(d)["error"]["tag"] == "method_not_allowed" and
          "POST" in (r.getheader("Allow") or ""), "GET files/list -> 405 + Allow")
    r, d = raw_post(A, "files/list", b"{nope")
    check(r.status == 400 and json.loads(d)["error"]["tag"] == "bad_request", "malformed JSON -> 400")
    r, d = raw_post(A, "files/list", b"[1,2]")
    check(r.status == 400, "JSON array body -> 400")
    r, d = raw_post(A, "files/get_metadata", b"")
    check(r.status == 400 and json.loads(d)["error"]["tag"] == "bad_request", "empty body = {} -> neither path nor id -> 400")
    expect(400, "bad_request", "path and id both", A.post, "files/get_metadata", {"path": "/", "id": "n:1"})
    expect(400, "bad_request", "path of wrong type", A.post, "files/get_metadata", {"path": 5})
    expect(400, "bad_request", "relative path", A.post, "files/get_metadata", {"path": "a/b"})
    expect(400, "bad_request", "trailing slash", A.post, "files/get_metadata", {"path": "/a/"})
    expect(400, "bad_request", "double slash", A.post, "files/get_metadata", {"path": "/a//b"})
    expect(400, "bad_request", "malformed id", A.post, "files/get_metadata", {"id": "x:1"})
    expect(404, "not_found", "unknown id", A.post, "files/get_metadata", {"id": "n:99999999"})
    expect(400, "bad_request", "recursive of wrong type", A.post, "files/list", {"path": "/", "recursive": "yes"})
    r, d = raw_post(A, "files/list", json.dumps({"path": "/", "pad": "x" * (1 << 20)}).encode())
    check(r.status == 413 and json.loads(d)["error"]["tag"] == "too_large", "JSON body > 1 MiB -> 413")
    check(A.post("files/list", {"path": "/", "future_field": 1})["entries"] is not None, "unknown fields ignored")
    root = A.meta("/")
    check(root["tag"] == "folder" and root["name"] == "" and root["path"] == "/" and root["parent_id"] is None,
          "root entry: name '', path /, parent_id null")
    check(A.post("files/get_metadata", {"id": root["id"]})["path"] == "/", "root by id")


def t_names():
    for name, why in ((".", "dot"), ("..", "dotdot"), (" lead", "leading space"), ("trail ", "trailing space"),
                      ("a\x01b", "control char"), ("a\x7fb", "DEL"), ("x" * 256, "256 bytes")):
        expect(400, "invalid_name", "name " + why, A.post, "files/create_folder", {"path": "/" + name})
    check(A.post("files/create_folder", {"path": "/" + "é" * 127})["tag"] == "folder", "254-byte UTF-8 name ok")
    r, d = raw_post(A, "files/create_folder", b'{"path":"/bad\xff\xfe"}')
    check(r.status == 400, "invalid UTF-8 -> 400")
    deep = "/" + "/".join(["d"] * 65)
    expect(400, "invalid_name", "path depth 65", A.post, "files/create_folder", {"path": deep, "parents": True})
    expect(400, "bad_request", "upper-case hash", A.post, "upload/start",
           {"files": [{"path": "/h", "size": 1, "chunks": [["A" * 64, 1]]}]})


def t_folders():
    f = A.post("files/create_folder", {"path": "/F"})
    check(f["tag"] == "folder" and f["path"] == "/F" and f["id"].startswith("n:") and f["server_modified"] > 0,
          "create_folder -> folder entry")
    expect(409, "conflict", "create existing", A.post, "files/create_folder", {"path": "/F"})
    check(A.post("files/create_folder", {"path": "/F", "autorename": True})["name"] == "F (1)", "autorename -> 'F (1)'")
    expect(404, "not_found", "missing parent", A.post, "files/create_folder", {"path": "/F/x/y"})
    g = A.post("files/create_folder", {"path": "/F/x/y", "parents": True})
    check(g["path"] == "/F/x/y", "parents:true creates ancestors")
    check(A.post("files/create_folder", {"path": "/F/x", "parents": True})["id"] == A.meta("/F/x")["id"],
          "parents:true on an existing folder returns it")
    up_entry(A, "/F/file.txt", b"hello")
    expect(409, "not_a_folder", "folder under a file", A.post, "files/create_folder", {"path": "/F/file.txt/z"})
    expect(409, "not_a_folder", "list a file", A.post, "files/list", {"path": "/F/file.txt"})
    check(A.post("files/create_folder", {"path": "/F/a.b.txt"})["name"] == "a.b.txt" and
          A.post("files/create_folder", {"path": "/F/a.b.txt", "autorename": True})["name"] == "a.b (1).txt",
          "autorename keeps the extension")
    check(A.post("files/create_folder", {"path": "/F/.hidden"})["name"] == ".hidden" and
          A.post("files/create_folder", {"path": "/F/.hidden", "autorename": True})["name"] == ".hidden (1)",
          "autorename: a leading dot is not an extension")


def t_upload():
    d1, d2 = rnd(3 << 20, 1), rnd(100000, 2)
    c1, c2 = dl.chunk_bytes(d1), dl.chunk_bytes(d2)
    files = [{"path": "/U/one.bin", "size": len(d1), "mtime": 1, "chunks": [list(x) for x in c1],
              "content_hash": dl.manifest_hash(c1)},
             {"path": "/U/two.bin", "size": len(d2), "mtime": 2, "chunks": [list(x) for x in c2]},
             {"path": "/U/dup.bin", "size": len(d2), "mtime": 3, "chunks": [list(x) for x in c2]},
             {"path": "/U/bad\x01", "size": 0, "chunks": []}]
    st = A.post("upload/start", {"files": files})
    check(st["upload_id"].startswith("u_") and st["expires"] > time.time() * 1000, "upload/start -> upload_id, expires")
    check([f["status"] for f in st["files"]] == ["ok", "ok", "ok", "error"] and
          st["files"][3]["error"]["tag"] == "invalid_name", "per-file error does not fail the batch")
    want = []
    for h, _ in c1 + c2:
        if h not in want:
            want.append(h)
    check(st["need"] == want, "need = distinct hashes in first-use order (%d)" % len(want))
    uid = st["upload_id"]
    src, off = {}, 0
    for h, n in c1:
        src[h] = d1[off:off + n]
        off += n
    src[c2[0][0]] = d2

    def put(h, body):
        r, d = A.raw("PUT", "/drive/v1/upload/%s/chunk/%s" % (uid, h), body, {"Content-Type": "application/octet-stream"})
        return r.status, (json.loads(d)["error"]["tag"] if d else None)

    h0 = c1[0][0]
    check(put(h0, src[h0][:-1] + b"\0") == (422, "hash_mismatch"), "chunk with wrong bytes -> 422 hash_mismatch")
    check(put(dl.blake3_hex(b"zz"), b"zz") == (400, "chunk_not_in_upload"), "chunk not in upload -> 400")
    check(put("Z" * 64, b"zz")[0] == 400, "chunk with a malformed hash -> 400")
    check(put(h0, src[h0]) == (204, None), "chunk PUT -> 204")
    check(put(h0, src[h0]) == (204, None), "chunk PUT again (idempotent) -> 204")
    s = A.get_json("/drive/v1/upload/" + uid)
    check([f["status"] for f in s["files"]] == ["pending", "pending", "pending", "error"] and h0 not in s["need"]
          and len(s["need"]) == len(want) - 1 and s["files"][0]["path"] == "/U/one.bin", "GET upload/<id>: pending + need")
    fin = A.post("upload/%s/finish" % uid, {"indexes": [1]})
    check(fin["files"][0]["tag"] == "error" and fin["files"][0]["error"]["tag"] == "missing_chunks"
          and fin["files"][0]["error"]["missing"] == [c2[0][0]], "finish without chunks -> missing_chunks")
    check(put(c2[0][0], d2) == (204, None), "second file's chunk")
    fin = A.post("upload/%s/finish" % uid, {"indexes": [1, 2]})
    e1, e2 = fin["files"][0]["entry"], fin["files"][1]["entry"]
    check(e1["size"] == len(d2) and e1["content_hash"] == dl.manifest_hash(c2) and e1["mtime"] == 2 and
          e1["rev"].startswith("r:") and e1["mime"] == "application/octet-stream" and e1["thumbnails"] == [],
          "finish subset -> entries")
    check(e2["content_hash"] == e1["content_hash"] and e2["id"] != e1["id"], "same content twice in one batch")
    fin = A.post("upload/%s/finish" % uid, {"indexes": [1]})
    check(fin["files"][0]["tag"] == "ok" and fin["files"][0]["entry"]["id"] == e1["id"], "finish repeated -> ok, same entry")
    for h in want[1:]:
        if h in src:
            put(h, src[h])
    fin = A.post("upload/%s/finish" % uid, {})
    check(fin["files"][0]["tag"] == "ok" and fin["files"][0]["entry"]["content_hash"] == dl.manifest_hash(c1),
          "finish rest -> ok")
    expect(404, "upload_not_found", "upload after the last commit", A.get_json, "/drive/v1/upload/" + uid)
    r, d = A.download(path="/U/one.bin")
    check(d == d1, "download equals upload (3 MiB)")
    # malformed manifests
    expect(400, "bad_manifest", "lengths != size", A.post, "upload/start",
           {"files": [{"path": "/U/x", "size": 5, "chunks": [[c2[0][0], 4]]}]})
    expect(400, "bad_manifest", "content_hash mismatch", A.post, "upload/start",
           {"files": [{"path": "/U/x", "size": len(d2), "chunks": [list(c2[0])], "content_hash": "0" * 64}]})
    expect(400, "bad_manifest", "zero-length chunk", A.post, "upload/start",
           {"files": [{"path": "/U/x", "size": 0, "chunks": [[c2[0][0], 0]]}]})
    expect(400, "bad_manifest", "chunk > 4 MiB", A.post, "upload/start",
           {"files": [{"path": "/U/x", "size": 5 << 20, "chunks": [[c2[0][0], 5 << 20]]}]})
    expect(400, "bad_request", "no files", A.post, "upload/start", {"files": []})
    expect(413, "too_many_files", "1001 files", A.post, "upload/start",
           {"files": [{"path": "/U/m%d" % i, "size": 0, "chunks": []} for i in range(1001)]})
    many = [[dl.blake3_hex(b"%d" % i), 1] for i in range(100001)]
    r, d = raw_post(A, "upload/start", json.dumps({"files": [{"path": "/U/big", "size": len(many), "chunks": many}]}).encode())
    check(r.status == 413 and json.loads(d)["error"]["tag"] in ("too_many_chunks", "too_large"),
          "100,001 chunks -> 413 (%s)" % json.loads(d)["error"]["tag"])
    # cancel
    st = A.post("upload/start", {"files": [{"path": "/U/c.bin", "size": 3, "chunks": [[dl.blake3_hex(b"abc"), 3]]}]})
    check(A.post("upload/%s/cancel" % st["upload_id"], {}) == {}, "cancel -> {}")
    expect(404, "upload_not_found", "finish after cancel", A.post, "upload/%s/finish" % st["upload_id"], {})
    expect(404, "upload_not_found", "unknown upload id", A.get_json, "/drive/v1/upload/u_0123456789abcdef")
    # empty file
    e = up_entry(A, "/U/empty", b"")
    check(e["size"] == 0 and e["content_hash"] == dl.EMPTY_HASH, "empty file: chunks [] and the empty hash")
    r, d = A.download(id=e["id"])
    check(r.status == 200 and d == b"", "empty download")
    # parent is a file
    st = A.post("upload/start", {"files": [{"path": "/U/empty/x", "size": 0, "chunks": []}]})
    check(st["files"][0]["status"] == "error" and st["files"][0]["error"]["tag"] == "not_a_folder",
          "upload under a file -> per-file not_a_folder")
    A.post("upload/%s/cancel" % st["upload_id"], {}, ok=(200, 404))
    check(up(A, "/U/new/deep/f", b"x")["tag"] == "ok" and A.meta("/U/new/deep")["tag"] == "folder",
          "missing parents are created")


def t_modes():
    e = up_entry(A, "/M/f.txt", b"v1")
    r = up(A, "/M/f.txt", b"v2")
    check(r["tag"] == "error" and r["error"]["tag"] == "conflict", "add onto existing -> conflict")
    r = up(A, "/M/f.txt", b"v2", autorename=True)
    check(r["tag"] == "ok" and r["entry"]["name"] == "f (1).txt", "add + autorename -> 'f (1).txt'")
    o = up_entry(A, "/M/f.txt", b"v2", mode="overwrite")
    check(o["id"] == e["id"] and o["rev"] != e["rev"] and o["size"] == 2, "overwrite -> same id, new rev")
    same = up_entry(A, "/M/f.txt", b"v2", mode="overwrite")
    check(same["rev"] == o["rev"], "overwrite with identical content -> no new version")
    r = up(A, "/M/f.txt", b"v3", mode="update", if_rev=e["rev"])
    check(r["tag"] == "error" and r["error"]["tag"] == "rev_mismatch", "update with stale if_rev -> rev_mismatch")
    r = up(A, "/M/f.txt", b"v3", mode="update", if_rev=e["rev"], autorename=True)
    check(r["tag"] == "ok" and r["entry"]["name"].startswith("f (conflicted copy ") and r["entry"]["name"].endswith(").txt"),
          "update conflict + autorename -> conflicted copy (%s)" % r["entry"]["name"])
    u = up_entry(A, "/M/f.txt", b"v3", mode="update", if_rev=o["rev"])
    check(u["id"] == e["id"] and u["rev"] != o["rev"], "update with current if_rev -> new version")
    n = up_entry(A, "/M/new.txt", b"n", mode="overwrite")
    check(n["name"] == "new.txt", "overwrite on a missing path creates")
    r = up(A, "/M", b"x", mode="overwrite")
    check(r["tag"] == "error" and r["error"]["tag"] in ("is_a_folder", "conflict"), "overwrite a folder -> error (%s)" % r["error"]["tag"])


def t_dedup():
    base = rnd(12 << 20, 7)
    c = dl.chunk_bytes(base)
    before = sql("SELECT count(*) FROM chunks")
    A.sent = 0
    up_entry(A, "/D/a.bin", base)
    check(A.sent >= len(base), "first upload sends every byte (%d)" % A.sent)
    mid = sql("SELECT count(*) FROM chunks")
    if before is not None:
        check(int(mid) - int(before) == len(c), "store gained %d chunk rows" % len(c))
    A.sent = 0
    st = A.post("upload/start", {"files": [{"path": "/D/b.bin", "size": len(base), "chunks": [list(x) for x in c]}]})
    check(st["need"] == [], "same file again: need = []")
    A.post("upload/%s/finish" % st["upload_id"], {})
    check(A.meta("/D/b.bin")["content_hash"] == dl.manifest_hash(c), "second copy committed without data")
    edited = base[:6000000] + b"EDITED IN THE MIDDLE" + base[6000000:]
    ce = dl.chunk_bytes(edited)
    A.sent = 0
    e = up_entry(A, "/D/a.bin", edited, mode="overwrite")
    new = [h for h, _ in ce if h not in {h for h, _ in c}]
    check(1 <= len(new) <= 3 and A.sent == sum(n for h, n in ce if h in new),
          "edited 12 MiB file sends only %d changed chunk(s), %d bytes" % (len(new), A.sent))
    after = sql("SELECT count(*) FROM chunks")
    if after is not None:
        check(int(after) - int(mid) == len(new), "store gained only the changed chunks")
    r, d = A.download(id=e["id"])
    check(d == edited, "edited file downloads intact")
    # small PUT dedups on storage
    s1 = A.put_small("/D/s1", b"small content")
    s2 = A.put_small("/D/s2", b"small content")
    check(s1["content_hash"] == s2["content_hash"], "single-request uploads of equal content share the hash")


def t_possession():
    data = rnd(2 << 20, 99)
    c = dl.chunk_bytes(data)
    ea = up_entry(A, "/P/secret.bin", data)
    st = B.post("upload/start", {"files": [{"path": "/b.bin", "size": len(data), "chunks": [list(x) for x in c]}]})
    check(st["need"] == [h for h, _ in c], "user B must send chunks A stores (no cross-user skip)")
    r, d = B.raw("GET", "/drive/v1/chunks/" + c[0][0])
    check(r.status == 404, "B cannot fetch A's chunk -> 404")
    r, d = B.raw("PUT", "/drive/v1/upload/%s/chunk/%s" % (st["upload_id"], c[0][0]), data[:c[0][1]],
                 {"Content-Type": "application/octet-stream"})
    check(r.status == 204, "B's PUT of a stored chunk -> 204 (same answer as a new one)")
    B.post("upload/%s/cancel" % st["upload_id"], {})
    r, d = B.raw("GET", "/drive/v1/chunks/" + c[0][0])
    check(r.status == 200, "having sent the bytes, B holds that chunk")
    r, d = B.raw("GET", "/drive/v1/chunks/" + c[1][0])
    check(r.status == 404, "but not A's other chunks")
    expect(404, "not_found", "B get_metadata of A's id", B.post, "files/get_metadata", {"id": ea["id"]})
    expect(404, "not_found", "B delete of A's id", B.post, "files/delete", {"id": ea["id"]})
    r, d = B.raw("GET", "/drive/v1/files/content?id=" + ea["id"])
    check(r.status == 404, "B download of A's id -> 404")
    expect(404, "not_found", "B move of A's id", B.post, "files/move", {"from_id": ea["id"], "to_path": "/stolen"})
    eb = up_entry(B, "/b.bin", data)
    st = B.post("upload/start", {"files": [{"path": "/b2.bin", "size": len(data), "chunks": [list(x) for x in c]}]})
    check(st["need"] == [], "after B uploads it, B may skip it")
    B.post("upload/%s/cancel" % st["upload_id"], {})
    check(B.raw("GET", "/drive/v1/chunks/" + c[0][0])[0].status == 200, "B can now fetch the chunk")
    B.post("files/delete", {"id": eb["id"]})
    B.post("files/empty_trash", {})


def t_small_put():
    e = A.put_small("/S/a.txt", b"hello world", mtime=42)
    check(e["size"] == 11 and e["mtime"] == 42 and e["mime"].startswith("text/plain"), "PUT files/content -> entry")
    r, d = A.raw("PUT", "/drive/v1/files/content?path=/S/b.txt", b"abc", {"Drive-Content-Hash": "0" * 64})
    check(r.status == 422 and json.loads(d)["error"]["tag"] == "hash_mismatch", "wrong Drive-Content-Hash -> 422")
    good = dl.manifest_hash(dl.chunk_bytes(b"abc"))
    r, d = A.raw("PUT", "/drive/v1/files/content?path=/S/b.txt", b"abc", {"Drive-Content-Hash": good})
    check(r.status == 200 and json.loads(d)["content_hash"] == good, "right Drive-Content-Hash -> 200")
    expect(409, "conflict", "PUT add onto existing", A.put_small, "/S/a.txt", b"x")
    check(A.put_small("/S/a.txt", b"x", autorename=True)["name"] == "a (1).txt", "PUT autorename=1")
    o = A.put_small("/S/a.txt", b"v2", mode="overwrite")
    check(o["id"] == e["id"] and o["rev"] != e["rev"], "PUT mode=overwrite")
    r, d = A.raw("PUT", "/drive/v1/files/content?" + urllib.parse.urlencode(
        {"path": "/S/a.txt", "mode": "update", "if_rev": e["rev"]}), b"v3")
    check(r.status == 409 and json.loads(d)["error"]["tag"] == "rev_mismatch", "PUT update stale if_rev -> 409")
    big = rnd(5 << 20, 5)
    r, d = A.raw("PUT", "/drive/v1/files/content?path=/S/big", big)
    check(r.status == 413, "PUT body > 4 MiB -> 413")
    mid = rnd(4 << 20, 6)
    e = A.put_small("/S/four.bin", mid)
    check(e["content_hash"] == dl.manifest_hash(dl.chunk_bytes(mid)), "PUT 4 MiB is chunked like the client would")
    r, d = A.raw("PUT", "/drive/v1/files/content?path=/S/bad%01name", b"x")
    check(r.status == 400 and json.loads(d)["error"]["tag"] == "invalid_name", "PUT invalid name -> 400")
    r, d = A.raw("PUT", "/drive/v1/files/content?path=/S/a.txt/x", b"x")
    check(r.status == 409 and json.loads(d)["error"]["tag"] == "not_a_folder", "PUT under a file -> 409")


def t_download():
    data = rnd(5 << 20, 11)
    e = up_entry(A, "/DL/f.html", data)
    q = "/drive/v1/files/content?id=" + e["id"]
    r, d = A.raw("GET", q)
    h = {k.lower(): v for k, v in r.getheaders()}
    check(r.status == 200 and d == data, "GET content 5 MiB")
    check(h.get("content-type", "").startswith("text/html") and h.get("content-length") == str(len(data)) and
          h.get("accept-ranges") == "bytes" and h.get("etag") == '"%s"' % e["content_hash"] and
          h.get("drive-content-hash") == e["content_hash"] and h.get("drive-rev") == e["rev"] and
          h.get("last-modified"), "content headers")
    check(h.get("x-content-type-options") == "nosniff" and "sandbox" in h.get("content-security-policy", ""),
          "nosniff + CSP sandbox")
    check(h.get("cache-control") == "private, no-cache" and h.get("content-disposition", "").startswith("inline;")
          and "filename*=UTF-8''f.html" in h["content-disposition"], "no-cache + inline disposition")
    r, d = A.raw("GET", q + "&dl=1")
    check(r.getheader("Content-Disposition", "").startswith("attachment;"), "dl=1 -> attachment")
    r, d = A.raw("GET", q + "&rev=" + e["rev"])
    check(r.status == 200 and "immutable" in r.getheader("Cache-Control", ""), "with rev -> immutable cache")
    for rng, a, b in (("bytes=0-0", 0, 0), ("bytes=1048570-3000000", 1048570, 3000000),
                      ("bytes=%d-" % (len(data) - 10), len(data) - 10, len(data) - 1),
                      ("bytes=-5", len(data) - 5, len(data) - 1), ("bytes=4000000-99999999", 4000000, len(data) - 1)):
        r, d = A.raw("GET", q, headers={"Range": rng})
        check(r.status == 206 and d == data[a:b + 1] and
              r.getheader("Content-Range") == "bytes %d-%d/%d" % (a, b, len(data)), "Range %s -> 206" % rng)
    r, d = A.raw("GET", q, headers={"Range": "bytes=%d-" % len(data)})
    check(r.status == 416 and r.getheader("Content-Range") == "bytes */%d" % len(data), "Range past the end -> 416")
    r, d = A.raw("GET", q, headers={"Range": "bytes=0-1,5-6"})
    check(r.status == 200 and len(d) == len(data), "multi-range -> whole body 200")
    r, d = A.raw("GET", q, headers={"Range": "bytes=0-9", "If-Range": '"%s"' % e["content_hash"]})
    check(r.status == 206 and len(d) == 10, "If-Range matching -> 206")
    r, d = A.raw("GET", q, headers={"Range": "bytes=0-9", "If-Range": '"%s"' % ("0" * 64)})
    check(r.status == 200 and len(d) == len(data), "If-Range stale -> 200 whole")
    r, d = A.raw("GET", q, headers={"If-None-Match": '"%s"' % e["content_hash"]})
    check(r.status == 304 and not d, "If-None-Match -> 304")
    r, d = A.raw("HEAD", q)
    check(r.status == 200 and not d and r.getheader("Content-Length") == str(len(data)), "HEAD -> headers only")
    r, d = A.raw("GET", "/drive/v1/files/content?path=/DL")
    check(r.status == 409 and json.loads(d)["error"]["tag"] == "is_a_folder", "content of a folder -> 409 is_a_folder")
    r, d = A.raw("GET", q + "&rev=r:999999999")
    check(r.status == 404, "unknown rev -> 404")
    r, d = A.raw("GET", "/drive/v1/files/content")
    check(r.status == 400, "content without id/path -> 400")
    e2 = up_entry(A, "/DL/f.html", b"new", mode="overwrite")
    r, d = A.raw("GET", q + "&rev=" + e["rev"])
    check(r.status == 200 and d == data, "old rev still downloads")
    r, d = A.raw("GET", "/drive/v1/files/content?path=" + urllib.parse.quote("/DL/f.html"))
    check(d == b"new" and r.getheader("Drive-Rev") == e2["rev"], "by path -> current version")


def t_manifest_chunks():
    data = rnd(6 << 20, 21)
    c = dl.chunk_bytes(data)
    e = up_entry(A, "/MC/f", data)
    m = A.post("files/get_manifest", {"id": e["id"]})
    check(m["size"] == len(data) and m["content_hash"] == e["content_hash"] and m["rev"] == e["rev"] and
          [tuple(x) for x in m["chunks"]] == c, "get_manifest = local chunking")
    m2 = A.post("files/get_manifest", {"path": "/MC/f", "rev": e["rev"]})
    check(m2["chunks"] == m["chunks"], "get_manifest by path + rev")
    expect(409, "is_a_folder", "get_manifest of a folder", A.post, "files/get_manifest", {"path": "/MC"})
    expect(404, "not_found", "get_manifest unknown rev", A.post, "files/get_manifest", {"id": e["id"], "rev": "r:999999999"})
    r, d = A.raw("GET", "/drive/v1/chunks/" + c[1][0])
    check(r.status == 200 and dl.blake3_hex(d) == c[1][0] and len(d) == c[1][1] and
          "immutable" in r.getheader("Cache-Control", "") and r.getheader("ETag") == '"%s"' % c[1][0],
          "GET chunks/<hash>")
    r, d = A.raw("HEAD", "/drive/v1/chunks/" + c[1][0])
    check(r.status == 200 and r.getheader("Content-Length") == str(c[1][1]), "HEAD chunks/<hash>")
    r, d = A.raw("GET", "/drive/v1/chunks/" + dl.blake3_hex(b"never stored"))
    check(r.status == 404 and json.loads(d)["error"]["tag"] == "not_found", "unknown chunk -> 404")
    r, d = A.raw("GET", "/drive/v1/chunks/nothex")
    check(r.status == 404, "malformed chunk hash -> 404")
    A.post("files/delete", {"id": e["id"]})
    r, d = A.raw("GET", "/drive/v1/chunks/" + c[1][0])
    check(r.status == 200, "chunks of trashed files stay readable")


def t_list():
    names = ["f%02d" % i for i in range(25)]
    A.upload([{"path": "/L/" + n, "src": n.encode()} for n in names])
    A.post("files/create_folder", {"path": "/L/zz-folder"})
    A.post("files/create_folder", {"path": "/L/aa-folder/sub", "parents": True})
    up_entry(A, "/L/aa-folder/sub/deep.txt", b"d")
    r = A.post("files/list", {"path": "/L", "limit": 10})
    check(len(r["entries"]) == 10 and r["has_more"] and r["entries"][0]["name"] == "aa-folder" and
          r["entries"][1]["name"] == "zz-folder" and r["entries"][2]["name"] == "f00", "list: folders first, by name, limit")
    allp = [x["name"] for x in r["entries"]]
    while r["has_more"]:
        r = A.post("files/list/continue", {"cursor": r["cursor"], "limit": 10})
        allp += [x["name"] for x in r["entries"]]
    check(allp == ["aa-folder", "zz-folder"] + names, "list/continue pages through all 27")
    r = A.post("files/list", {"path": "/L", "recursive": True})
    paths = [x["path"] for x in r["entries"]]
    check(len(paths) == 29 and paths.index("/L/aa-folder") < paths.index("/L/aa-folder/sub") <
          paths.index("/L/aa-folder/sub/deep.txt"), "recursive: whole subtree, parents first")
    r = A.post("files/list", {"path": "/L", "limit": 99999})
    check(len(r["entries"]) == 27 and not r["has_more"], "limit clamped (max 2000)")
    r = A.post("files/list", {"id": A.meta("/L")["id"], "limit": 0})
    check(len(r["entries"]) >= 1, "limit 0 -> clamped to at least 1")
    expect(400, "bad_request", "continue with a garbage cursor", A.post, "files/list/continue", {"cursor": "garbage"})
    expect(404, "not_found", "list missing folder", A.post, "files/list", {"path": "/L/none"})


def t_changes():
    A.post("files/create_folder", {"path": "/C/in", "parents": True})
    A.post("files/create_folder", {"path": "/C2"})
    cur = A.post("files/list/get_latest_cursor", {"path": "/C", "recursive": True})["cursor"]
    flat = A.post("files/list/get_latest_cursor", {"path": "/C"})["cursor"]
    r = A.post("files/list/continue", {"cursor": cur})
    check(r["entries"] == [] and not r["has_more"], "no changes yet -> []")
    a = up_entry(A, "/C/in/a.txt", b"a")
    b = up_entry(A, "/C/b.txt", b"b")
    out = up_entry(A, "/C2/moving-in.txt", b"m")
    A.post("files/move", {"from_path": "/C2/moving-in.txt", "to_path": "/C/in/moved.txt"})
    A.post("files/move", {"from_path": "/C/b.txt", "to_path": "/C2/b.txt"})
    A.post("files/delete", {"path": "/C/in/a.txt"})
    r = A.post("files/list/continue", {"cursor": cur})
    by = {x["id"]: x for x in r["entries"]}
    check(by.get(a["id"], {}).get("tag") == "deleted", "trashed file -> deleted entry")
    check(by.get(b["id"], {}).get("tag") == "deleted", "moved out of scope -> deleted entry")
    check(by.get(out["id"], {}).get("path") == "/C/in/moved.txt", "moved into scope -> normal entry")
    check(len(r["entries"]) == len(by), "at most one entry per node")
    r2 = A.post("files/list/continue", {"cursor": r["cursor"]})
    check(r2["entries"] == [], "caught up -> []")
    o = up_entry(A, "/C/in/moved.txt", b"changed", mode="overwrite")
    r2 = A.post("files/list/continue", {"cursor": r2["cursor"]})
    check([(x["id"], x.get("rev")) for x in r2["entries"]] == [(o["id"], o["rev"])], "overwrite -> entry with the new rev")
    rr = A.post("files/restore_revision", {"id": o["id"], "rev": out["rev"]})
    r2 = A.post("files/list/continue", {"cursor": r2["cursor"]})
    check([x.get("rev") for x in r2["entries"]] == [rr["rev"]], "restore_revision -> entry with the new rev")
    r, d = A.raw("PUT", "/drive/v1/files/thumbnail?id=%s&rev=%s&size=256" % (o["id"], rr["rev"]), WEBP,
                 {"Content-Type": "image/webp"})
    r2 = A.post("files/list/continue", {"cursor": r2["cursor"]})
    check([x.get("thumbnails") for x in r2["entries"]] == [[256]], "new thumbnail -> entry with thumbnails")
    r = r2
    r = A.post("files/list/continue", {"cursor": flat})
    ids = {x["id"] for x in r["entries"]}
    check(b["id"] in ids and out["id"] not in ids, "non-recursive cursor sees only direct children")
    # longpoll
    cur = A.post("files/list/get_latest_cursor", {"path": "/C", "recursive": True})["cursor"]
    res = {}

    def poll():
        t = time.time()
        r, d = A.clone().raw("GET", "/drive/v1/changes/longpoll?" + urllib.parse.urlencode({"cursor": cur, "timeout": 30}))
        res["r"], res["t"] = (r.status, json.loads(d)), time.time() - t

    th = threading.Thread(target=poll)
    th.start()
    time.sleep(1.5)
    up_entry(A, "/C/wake.txt", b"w")
    th.join(40)
    check(res.get("r", (0, {}))[0] == 200 and res["r"][1].get("changes") is True and res["t"] < 10,
          "longpoll wakes on a change (%.1f s)" % res.get("t", -1))
    r, d = A.raw("GET", "/drive/v1/changes/longpoll?" + urllib.parse.urlencode({"cursor": cur, "timeout": 30}))
    check(r.status == 200 and json.loads(d)["changes"] is True, "longpoll behind the journal returns at once")
    r, d = A.raw("GET", "/drive/v1/changes/longpoll?cursor=garbage")
    check(r.status == 400, "longpoll garbage cursor -> 400")
    # cursor_reset: scope deleted
    A.post("files/create_folder", {"path": "/C3"})
    c3 = A.post("files/list/get_latest_cursor", {"path": "/C3"})["cursor"]
    A.post("files/delete", {"path": "/C3"})
    expect(409, "cursor_reset", "continue after the scope was deleted", A.post, "files/list/continue", {"cursor": c3})


def t_move_copy_delete():
    A.post("files/create_folder", {"path": "/MV/a/b", "parents": True})
    f = up_entry(A, "/MV/a/f.txt", b"f")
    m = A.post("files/move", {"from_path": "/MV/a/f.txt", "to_path": "/MV/a/g.txt"})
    check(m["id"] == f["id"] and m["rev"] == f["rev"] and m["name"] == "g.txt", "rename keeps id and rev")
    m = A.post("files/move", {"from_id": f["id"], "to_path": "/MV/g.txt"})
    check(m["path"] == "/MV/g.txt" and m["parent_id"] == A.meta("/MV")["id"], "move to another folder")
    check(A.post("files/move", {"from_id": f["id"], "to_path": "/MV/g.txt"})["id"] == f["id"], "move onto itself -> no-op")
    expect(400, "cycle", "folder into its descendant", A.post, "files/move", {"from_path": "/MV/a", "to_path": "/MV/a/b/a"})
    expect(400, "cycle", "folder into itself", A.post, "files/move", {"from_path": "/MV/a", "to_path": "/MV/a/a"})
    up_entry(A, "/MV/h.txt", b"h")
    expect(409, "conflict", "move onto an existing name", A.post, "files/move", {"from_path": "/MV/h.txt", "to_path": "/MV/g.txt"})
    check(A.post("files/move", {"from_path": "/MV/h.txt", "to_path": "/MV/g.txt", "autorename": True})["name"] == "g (1).txt",
          "move + autorename")
    expect(404, "not_found", "move to a missing parent", A.post, "files/move", {"from_path": "/MV/g.txt", "to_path": "/MV/no/g.txt"})
    expect(409, "not_a_folder", "move under a file", A.post, "files/move", {"from_path": "/MV/a", "to_path": "/MV/g.txt/a"})
    expect(409, "rev_mismatch", "move with stale if_rev", A.post, "files/move",
           {"from_path": "/MV/g.txt", "to_path": "/MV/g2.txt", "if_rev": "r:1"})
    check(A.post("files/move", {"from_path": "/MV/g.txt", "to_path": "/MV/g2.txt", "if_rev": f["rev"]})["name"] == "g2.txt",
          "move with current if_rev")
    expect(404, "not_found", "move a missing source", A.post, "files/move", {"from_path": "/MV/none", "to_path": "/MV/x"})
    expect(400, "bad_request", "move the root", A.post, "files/move", {"from_path": "/", "to_path": "/x"})
    expect(400, "invalid_name", "move to an invalid name", A.post, "files/move", {"from_path": "/MV/g2.txt", "to_path": "/MV/ bad"})
    # copy
    c = A.post("files/copy", {"from_path": "/MV/g2.txt", "to_path": "/MV/copy.txt"})
    check(c["id"] != f["id"] and c["rev"] != f["rev"] and c["content_hash"] == f["content_hash"], "copy: new id/rev, same hash")
    up_entry(A, "/MV/a/b/inner.txt", b"i")
    cf = A.post("files/copy", {"from_path": "/MV/a", "to_path": "/MV/a-copy"})
    check(cf["tag"] == "folder" and A.meta("/MV/a-copy/b/inner.txt")["content_hash"] == A.meta("/MV/a/b/inner.txt")["content_hash"],
          "folder copy copies the subtree")
    expect(409, "conflict", "copy onto an existing name", A.post, "files/copy", {"from_path": "/MV/a", "to_path": "/MV/a-copy"})
    check(A.post("files/copy", {"from_path": "/MV/a", "to_path": "/MV/a-copy", "autorename": True})["name"] == "a-copy (1)",
          "copy + autorename")
    expect(400, "cycle", "copy a folder into itself", A.post, "files/copy", {"from_path": "/MV/a", "to_path": "/MV/a/b/x"})
    # delete
    d = A.post("files/delete", {"path": "/MV/copy.txt"})
    check(d["tag"] == "deleted" and d["id"] == c["id"] and d["deleted_at"] > 0 and d["path"] == "/MV/copy.txt",
          "delete -> deleted entry")
    expect(404, "not_found", "get_metadata after delete", A.post, "files/get_metadata", {"id": c["id"]})
    expect(400, "bad_request", "delete the root", A.post, "files/delete", {"path": "/"})
    expect(409, "rev_mismatch", "delete with stale if_rev", A.post, "files/delete", {"path": "/MV/g2.txt", "if_rev": "r:1"})
    expect(404, "not_found", "delete a missing path", A.post, "files/delete", {"path": "/MV/none"})
    # batch
    r = A.post("files/move_batch", {"entries": [{"from_path": "/MV/g2.txt", "to_path": "/MV/g3.txt"},
                                                {"from_path": "/MV/none", "to_path": "/MV/x"},
                                                {"from_path": "/MV/g (1).txt", "to_path": "/MV/g4.txt"}]})
    t = [x["tag"] for x in r["entries"]]
    check(t == ["ok", "error", "ok"] and r["entries"][1]["error"]["tag"] == "not_found" and
          r["entries"][2]["entry"]["name"] == "g4.txt", "move_batch: independent items in order")
    r = A.post("files/copy_batch", {"entries": [{"from_path": "/MV/g3.txt", "to_path": "/MV/c1"},
                                                {"from_path": "/MV/g3.txt", "to_path": "/MV/c1"}]})
    check([x["tag"] for x in r["entries"]] == ["ok", "error"] and r["entries"][1]["error"]["tag"] == "conflict", "copy_batch")
    r = A.post("files/delete_batch", {"entries": [{"path": "/MV/c1"}, {"path": "/MV/c1"}, {"id": "n:99999999"}]})
    check([x["tag"] for x in r["entries"]] == ["ok", "error", "error"] and r["entries"][0]["entry"]["tag"] == "deleted",
          "delete_batch")
    expect(413, "too_many_entries", "batch of 1001", A.post, "files/delete_batch",
           {"entries": [{"path": "/x%d" % i} for i in range(1001)]})
    expect(400, "bad_request", "batch without entries", A.post, "files/move_batch", {})


def t_trash():
    wipe(A)
    A.post("files/create_folder", {"path": "/T/sub", "parents": True})
    f1 = up_entry(A, "/T/sub/one.txt", b"one!")
    f2 = up_entry(A, "/T/two.txt", b"two!!")
    A.post("files/delete", {"path": "/T/sub"})
    time.sleep(0.01)
    A.post("files/delete", {"path": "/T/two.txt"})
    r = A.post("files/list_trash", {})
    names = [e["name"] for e in r["entries"]]
    check(names == ["two.txt", "sub"] and r["entries"][0]["original_path"] == "/T/two.txt" and
          r["entries"][0]["deleted_at"] >= r["entries"][1]["deleted_at"], "list_trash: top-level only, newest first")
    r = A.post("files/list_trash", {"limit": 1})
    check(len(r["entries"]) == 1 and r["has_more"], "list_trash limit -> has_more")
    r = A.post("files/list_trash", {"limit": 1, "cursor": r["cursor"]})
    check([e["name"] for e in r["entries"]] == ["sub"] and not r["has_more"], "list_trash cursor")
    u = A.post("users/get_space_usage", {})
    check(u["trash"] == 9 and u["current"] == 0 and u["used"] == u["current"] + u["versions"] + u["trash"],
          "usage counts trash (%s)" % u)
    sub = A.post("files/restore", {"id": A.post("files/list_trash", {})["entries"][1]["id"]})
    check(sub["path"] == "/T/sub" and A.meta("/T/sub/one.txt")["id"] == f1["id"], "restore folder with subtree, same ids")
    up_entry(A, "/T/two.txt", b"squatter")
    t2 = A.post("files/restore", {"id": f2["id"]})
    check(t2["name"] == "two (1).txt", "restore onto a taken name -> autorename")
    A.post("files/delete", {"id": f2["id"]})
    A.post("files/delete", {"path": "/T"})
    r = A.post("files/restore", {"id": f2["id"]})
    check(r["path"] == "/T/two (1).txt" and A.meta("/T")["tag"] == "folder", "restore recreates missing parents")
    r = A.post("files/restore", {"id": f1["id"], "to_path": "/elsewhere/one.txt"}) if False else None
    A.post("files/delete", {"id": f2["id"]})
    r = A.post("files/restore", {"id": f2["id"], "to_path": "/T2/renamed.txt"})
    check(r["path"] == "/T2/renamed.txt", "restore to to_path")
    expect(404, "not_found", "restore a live item", A.post, "files/restore", {"id": f2["id"]})
    expect(404, "not_found", "purge a live item", A.post, "files/purge", {"id": f2["id"]})
    A.post("files/delete", {"id": f2["id"]})
    check(A.post("files/purge", {"id": f2["id"]}) == {}, "purge -> {}")
    expect(404, "not_found", "restore after purge", A.post, "files/restore", {"id": f2["id"]})
    check(not any(e["id"] == f2["id"] for e in A.post("files/list_trash", {})["entries"]), "purged item leaves the trash")
    A.post("files/delete", {"path": "/T2"})
    n = A.post("files/empty_trash", {})["purged"]
    check(n >= 2 and A.post("files/list_trash", {})["entries"] == [], "empty_trash -> purged count (%d)" % n)


def t_revisions():
    e1 = up_entry(A, "/R/doc.txt", b"version one", mtime=1000)
    e2 = up_entry(A, "/R/doc.txt", b"version two!", mode="overwrite", mtime=2000)
    e3 = up_entry(A, "/R/doc.txt", b"version three", mode="overwrite", mtime=3000)
    r = A.post("files/list_revisions", {"path": "/R/doc.txt"})
    revs = [x["rev"] for x in r["entries"]]
    me = A.get_json("/drive/v1/session")["user"]["username"]
    check(revs == [e3["rev"], e2["rev"], e1["rev"]] and not r["is_deleted"] and
          r["entries"][2]["size"] == 11 and r["entries"][2]["author"] == me and r["entries"][1]["mtime"] == 2000,
          "list_revisions newest first with author")
    check(len(A.post("files/list_revisions", {"id": e1["id"], "limit": 2})["entries"]) == 2, "list_revisions limit")
    u = A.post("users/get_space_usage", {})
    check(u["versions"] >= 23, "old versions count in usage (%d)" % u["versions"])
    rr = A.post("files/restore_revision", {"path": "/R/doc.txt", "rev": e1["rev"]})
    check(rr["rev"] not in revs and rr["content_hash"] == e1["content_hash"], "restore_revision -> new rev, old content")
    check(A.download(path="/R/doc.txt")[1] == b"version one", "restored content is current")
    check(len(A.post("files/list_revisions", {"path": "/R/doc.txt"})["entries"]) == 4, "history not rewritten")
    expect(404, "not_found", "restore unknown rev", A.post, "files/restore_revision", {"path": "/R/doc.txt", "rev": "r:999999999"})
    expect(409, "is_a_folder", "list_revisions of a folder", A.post, "files/list_revisions", {"path": "/R"})
    A.post("files/delete", {"path": "/R/doc.txt"})
    r = A.post("files/list_revisions", {"id": e1["id"]})
    check(r["is_deleted"] and len(r["entries"]) == 4, "list_revisions of a trashed file")
    r, d = A.raw("GET", "/drive/v1/files/content?id=%s&rev=%s" % (e1["id"], e2["rev"]))
    check(r.status == 200 and d == b"version two!", "old rev of a trashed file downloads")


def t_search():
    for p in ("/Q/Beach-2026-07.jpg", "/Q/beach-old.jpg", "/Q/Café menu.pdf", "/Q/sub/2026 report.txt", "/Q/gone 2026.txt"):
        up_entry(A, p, p.encode())
    A.post("files/create_folder", {"path": "/Q/Beach folder"})
    A.post("files/delete", {"path": "/Q/gone 2026.txt"})
    names = lambda r: sorted(e["name"] for e in r["entries"])
    check(names(A.post("files/search", {"query": "beach 2026"})) == ["Beach-2026-07.jpg"], "words prefix-match (beach 2026)")
    check(names(A.post("files/search", {"query": "bea"})) == ["Beach folder", "Beach-2026-07.jpg", "beach-old.jpg"],
          "prefix, case-insensitive")
    check(names(A.post("files/search", {"query": "cafe"})) == ["Café menu.pdf"], "diacritics removed")
    check(names(A.post("files/search", {"query": "beach", "kind": "folder"})) == ["Beach folder"], "kind folder")
    check(names(A.post("files/search", {"query": "beach", "kind": "file"})) == ["Beach-2026-07.jpg", "beach-old.jpg"], "kind file")
    check(names(A.post("files/search", {"query": "2026", "path": "/Q/sub"})) == ["2026 report.txt"], "path limits the subtree")
    check("gone 2026.txt" not in names(A.post("files/search", {"query": "gone"})), "trashed items not found")
    r = A.post("files/search", {"query": "beach", "limit": 1})
    check(len(r["entries"]) == 1 and r["has_more"], "search limit -> has_more")
    check(A.post("files/search", {"query": "\"*)(", "path": "/Q"})["entries"] == [], "FTS syntax is escaped")
    expect(400, "bad_request", "query > 100 chars", A.post, "files/search", {"query": "x" * 101})
    expect(400, "bad_request", "bad kind", A.post, "files/search", {"query": "x", "kind": "dir"})
    A.post("files/move", {"from_path": "/Q/beach-old.jpg", "to_path": "/Q/renamed-sand.jpg"})
    check(names(A.post("files/search", {"query": "sand"})) == ["renamed-sand.jpg"], "rename updates the index")


def t_usage_quota():
    wipe(A)
    up_entry(A, "/u1", b"x" * 1000)
    up_entry(A, "/u2", b"x" * 1000)        # same content: counted once
    up_entry(A, "/u3", b"y" * 500)
    u = A.post("users/get_space_usage", {})
    check(u["current"] == 1500 and u["quota"] is None and u["used"] == 1500, "usage dedups within the drive (%s)" % u)
    if not REMOTE:
        print("SKIP quota (no --remote)")
        return
    uid = A.get_json("/drive/v1/session")["user"]["id"]
    sql("UPDATE ns SET quota = 3000 WHERE owner_id = %d" % uid)
    try:
        check(A.post("users/get_space_usage", {})["quota"] == 3000, "quota reported")
        st = err(A.post, "upload/start", {"files": [{"path": "/big", "size": 2000,
                                                     "chunks": [[dl.blake3_hex(b"q"), 2000]]}]})
        check(st == (507, "quota_exceeded"), "upload over quota -> 507 quota_exceeded (%s)" % (st,))
        r, d = A.raw("PUT", "/drive/v1/files/content?path=/big2", b"z" * 2000)
        check(r.status == 507, "PUT over quota -> 507")
        check(up(A, "/fits", b"f" * 1000)["tag"] == "ok", "upload within quota ok")
    finally:
        sql("UPDATE ns SET quota = NULL WHERE owner_id = %d" % uid)


WEBP = base64.b64decode("UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")


def t_thumbs():
    e = up_entry(A, "/TH/pic.jpg", rnd(300000, 31))
    q = "/drive/v1/files/thumbnail?id=%s&rev=%s&size=256" % (e["id"], e["rev"])
    r, d = A.raw("PUT", q, WEBP, {"Content-Type": "image/webp"})
    check(r.status == 204, "PUT thumbnail -> 204")
    check(A.meta("/TH/pic.jpg")["thumbnails"] == [256], "entry lists the thumbnail size")
    r, d = A.raw("GET", "/drive/v1/files/thumbnail?id=%s&size=256" % e["id"])
    check(r.status == 200 and d == WEBP and r.getheader("Content-Type") == "image/webp" and
          r.getheader("Cache-Control") == "private, no-cache" and r.getheader("ETag"), "GET thumbnail (no rev)")
    r, d = A.raw("GET", q)
    check(r.status == 200 and "immutable" in r.getheader("Cache-Control", ""), "GET thumbnail with rev -> immutable")
    c = A.post("files/copy", {"from_path": "/TH/pic.jpg", "to_path": "/TH/copy.jpg"})
    check(c["thumbnails"] == [256], "copies share the thumbnail")
    r, d = A.raw("GET", "/drive/v1/files/thumbnail?id=%s&size=2048" % e["id"])
    check(r.status == 404, "missing size -> 404")
    r, d = A.raw("PUT", q.replace("size=256", "size=512"), WEBP, {"Content-Type": "image/webp"})
    check(r.status == 400, "size 512 -> 400")
    r, d = A.raw("PUT", q, WEBP, {"Content-Type": "image/gif"})
    check(r.status == 415 and json.loads(d)["error"]["tag"] == "unsupported_media_type", "gif -> 415")
    r, d = A.raw("PUT", q, b"\0" * (65 << 10), {"Content-Type": "image/png"})
    check(r.status == 413, "256 thumbnail > 64 KiB -> 413")
    r, d = A.raw("PUT", q.replace("size=256", "size=2048"), b"\0" * (900 << 10), {"Content-Type": "image/jpeg"})
    check(r.status == 204, "2048 thumbnail of 900 KiB -> 204")
    r, d = A.raw("PUT", "/drive/v1/files/thumbnail?id=%s&rev=r:999999999&size=256" % e["id"], WEBP, {"Content-Type": "image/webp"})
    check(r.status == 404, "thumbnail for a foreign rev -> 404")
    r, d = A.raw("PUT", q, WEBP, {"Content-Type": "image/webp"}) if False else (None, None)
    r, d = B.raw("GET", "/drive/v1/files/thumbnail?id=%s&size=256" % e["id"])
    check(r.status == 404, "other user -> 404")


def t_zip():
    A.post("files/create_folder", {"path": "/Z/empty", "parents": True})
    files = {"/Z/a.txt": b"alpha", "/Z/dir/b.bin": rnd(5 << 20, 41), "/Z/dir/ünï.txt": b"utf8"}
    for p, d in files.items():
        up_entry(A, p, d)
    zid = A.meta("/Z")["id"]
    r, d = A.raw("GET", "/drive/v1/files/download_zip?id=" + zid)
    check(r.status == 200 and r.getheader("Content-Type") == "application/zip" and
          'Z.zip' in r.getheader("Content-Disposition", ""), "download_zip folder -> Z.zip")
    z = zipfile.ZipFile(io.BytesIO(d))
    got = {i.filename: z.read(i) for i in z.infolist() if not i.is_dir()}
    dirs = [i.filename for i in z.infolist() if i.is_dir()]
    check(z.testzip() is None and got == {k[3:]: v for k, v in files.items()} and "empty/" in dirs,
          "zip contents, CRCs, names, empty folder")
    ids = [A.meta("/Z/a.txt")["id"], A.meta("/Z/dir")["id"]]
    r, d = A.raw("GET", "/drive/v1/files/download_zip?" + urllib.parse.urlencode([("id", i) for i in ids] + [("name", "sel.zip")]))
    z = zipfile.ZipFile(io.BytesIO(d))
    check(r.status == 200 and "sel.zip" in r.getheader("Content-Disposition", "") and
          sorted(i.filename for i in z.infolist() if not i.is_dir()) == ["a.txt", "dir/b.bin", "dir/ünï.txt"],
          "download_zip selection")
    r, d = A.raw("GET", "/drive/v1/files/download_zip?id=n:99999999")
    check(r.status == 404, "zip of an unknown id -> 404")
    r, d = A.raw("GET", "/drive/v1/files/download_zip")
    check(r.status == 400, "zip without ids -> 400")
    r, d = A.raw("GET", "/drive/v1/files/download_zip?" + urllib.parse.urlencode([("id", "n:%d" % (10 ** 9 + i)) for i in range(1001)]))
    check(r.status == 413, "zip of 1001 ids (%d-byte URL) -> 413 (%d)" % (len(urllib.parse.urlencode([("id", "n:1000000000")] * 1001)), r.status))


TESTS = [("auth", t_auth), ("tokens", t_tokens), ("protocol", t_protocol), ("names", t_names),
         ("folders", t_folders), ("upload", t_upload), ("modes", t_modes), ("dedup", t_dedup),
         ("possession", t_possession), ("small_put", t_small_put), ("download", t_download),
         ("manifest", t_manifest_chunks), ("list", t_list), ("changes", t_changes),
         ("move_copy_delete", t_move_copy_delete), ("trash", t_trash), ("revisions", t_revisions),
         ("search", t_search), ("usage", t_usage_quota), ("thumbs", t_thumbs), ("zip", t_zip)]


def main():
    global A, B, REMOTE, A_BASE
    ap = argparse.ArgumentParser()
    ap.add_argument("base")
    ap.add_argument("cookie_a")
    ap.add_argument("cookie_b")
    ap.add_argument("--remote")
    ap.add_argument("--only")
    a = ap.parse_args()
    A_BASE, REMOTE = a.base, a.remote
    A = dl.Client(a.base, cookie=a.cookie_a)
    B = dl.Client(a.base, cookie=a.cookie_b)
    wipe(A)
    only = set(a.only.split(",")) if a.only else None
    for name, fn in TESTS:
        if only and name not in only:
            continue
        print("== " + name)
        try:
            fn()
        except Exception as e:
            import traceback
            traceback.print_exc()
            check(False, "%s raised %r" % (name, e))
    wipe(A)
    print("%d passed, %d failed" % (PASS, FAIL))
    for f in FAILED:
        print("  failed: " + f)
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
