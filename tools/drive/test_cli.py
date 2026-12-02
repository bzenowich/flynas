#!/usr/bin/env python3
"""test_cli.py: tools/drive/flydrive.py end to end (storage-design §10
phase 2): a 10,000-file tree is uploaded, re-uploaded (must send ~0
bytes), downloaded and compared; mv/rm/ls/mkdir; sync-down full, then
incremental after remote edits (an edited big file fetches only its
changed chunks).

  test_cli.py BASE COOKIE [--files N] [--work DIR]

Runs as a throwaway user (test-cli.sh); that user's drive is wiped.
"""
import argparse, contextlib, filecmp, io, os, random, shutil, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drivelib as dl
import flydrive

PASS = FAIL = 0


def check(cond, msg):
    global PASS, FAIL
    PASS, FAIL = PASS + bool(cond), FAIL + (not cond)
    print(("PASS " if cond else "FAIL ") + msg)
    return cond


def fly(base, cookie, *args):
    """Run flydrive in-process; returns (exit code, stdout)."""
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = flydrive.main(["--base", base, "--cookie", cookie] + list(args))
    return rc, out.getvalue()


def make_tree(top, n, seed):
    r = random.Random(seed)
    total = 0
    for i in range(n):
        d = os.path.join(top, "d%02d" % (i % 37), "s%d" % (i % 5))
        os.makedirs(d, exist_ok=True)
        size = r.choice((0, 1, 100, 1000, 4096, 8000, 16000, 30000))
        with open(os.path.join(d, "f%05d.dat" % i), "wb") as f:
            f.write(r.randbytes(size))
        total += size
    os.makedirs(os.path.join(top, "empty-dir"), exist_ok=True)
    return total


def same_tree(a, b):
    c = filecmp.dircmp(a, b, ignore=[flydrive.STATE])
    if c.left_only or c.right_only or c.diff_files or c.funny_files:
        print("  differ:", c.left_only[:3], c.right_only[:3], c.diff_files[:3])
        return False
    _, mism, err = filecmp.cmpfiles(a, b, c.common_files, shallow=False)
    if mism or err:
        print("  content differs:", mism[:3], err[:3])
        return False
    return all(same_tree(os.path.join(a, d), os.path.join(b, d)) for d in c.common_dirs)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base")
    ap.add_argument("cookie")
    ap.add_argument("--files", type=int, default=10000)
    ap.add_argument("--work", default=os.path.join(os.environ.get("TMPDIR", "/tmp"), "flydrive-test"))
    a = ap.parse_args()
    B, K = a.base, a.cookie
    c = dl.Client(B, cookie=K)
    es, _ = c.list_all("/")
    if es:
        c.post("files/delete_batch", {"entries": [{"id": e["id"]} for e in es]})
    c.post("files/empty_trash", {})
    shutil.rmtree(a.work, ignore_errors=True)
    src = os.path.join(a.work, "tree")
    total = make_tree(src, a.files, random.getrandbits(32))
    print("tree: %d files, %d bytes" % (a.files, total))

    t = time.time()
    rc, out = fly(B, K, "put", "-j", "4", src, "/cli")
    t1 = time.time() - t
    print("  " + out.strip())
    check(rc == 0 and ("%d files" % a.files) in out, "put %d-file tree (%.1f s, %.0f files/s)" % (a.files, t1, a.files / t1))
    es, _ = c.list_all("/cli/tree", recursive=True)
    check(sum(1 for e in es if e["tag"] == "file") == a.files, "server lists %d files" % a.files)

    t = time.time()
    rc, out = fly(B, K, "put", "--overwrite", src, "/cli")
    t2 = time.time() - t
    print("  " + out.strip())
    check(rc == 0 and "sent 0 B" in out, "re-upload of the tree sends 0 bytes (%.1f s)" % t2)
    revs = c.post("files/list_revisions", {"path": "/cli/tree/d00/s0/f00000.dat"})["entries"]
    check(len(revs) == 1, "identical re-upload makes no new versions")
    rc, out = fly(B, K, "put", src, "/cli")
    check(rc == 1, "re-upload without --overwrite reports conflicts")

    dst = os.path.join(a.work, "got")
    t = time.time()
    rc, out = fly(B, K, "get", "/cli/tree", dst)
    check(rc == 0 and same_tree(src, dst), "get tree: identical to the source (%.1f s)" % (time.time() - t))
    shutil.rmtree(dst)

    rc, out = fly(B, K, "ls", "/cli/tree")
    check(rc == 0 and out.split()[:2] == ["d00/", "d01/"] and "empty-dir/" in out, "ls")
    rc, out = fly(B, K, "ls", "-l", "/cli/tree/d00/s0")
    check(rc == 0 and "f00000.dat" in out, "ls -l")
    rc, out = fly(B, K, "mkdir", "-p", "/cli/x/y")
    check(rc == 0 and out.strip() == "/cli/x/y", "mkdir -p")
    rc, out = fly(B, K, "mv", "/cli/x", "/cli/z")
    check(rc == 0 and out.strip() == "/cli/z" and c.meta("/cli/z/y")["tag"] == "folder", "mv")
    rc, out = fly(B, K, "rm", "/cli/z")
    check(rc == 0, "rm")
    rc, out = fly(B, K, "rm", "/cli/nope")
    check(rc == 1, "rm of a missing path fails")

    # sync-down
    big = random.randbytes(20 << 20)
    bigp = os.path.join(a.work, "big.bin")
    open(bigp, "wb").write(big)
    fly(B, K, "put", bigp, "/cli/tree")
    mirror = os.path.join(a.work, "mirror")
    t = time.time()
    rc, out = fly(B, K, "sync-down", "/cli/tree", mirror)
    shutil.copy(bigp, os.path.join(src, "big.bin"))
    check(rc == 0 and same_tree(src, mirror), "sync-down full (%.1f s): %s" % (time.time() - t, out.strip()))
    rc, out = fly(B, K, "sync-down", "/cli/tree", mirror)
    check(rc == 0 and "0 files fetched" in out, "sync-down again: nothing to fetch")
    # remote edits: big file edited in the middle, a rename, a folder move, deletes, a new file
    edited = big[:10000000] + b"remote edit" + big[10000000:]
    c.upload([{"path": "/cli/tree/big.bin", "src": edited, "mode": "overwrite"}])
    c.post("files/move", {"from_path": "/cli/tree/d01/s1/f00001.dat", "to_path": "/cli/tree/d01/renamed.dat"})
    c.post("files/move", {"from_path": "/cli/tree/d02", "to_path": "/cli/tree/d03/d02-moved"})
    c.post("files/delete", {"path": "/cli/tree/d04"})
    c.post("files/delete", {"path": "/cli/tree/d05/s0/f00005.dat"})
    c.put_small("/cli/tree/new.txt", b"new file")
    t = time.time()
    rc, out = fly(B, K, "sync-down", "/cli/tree", mirror)
    print("  " + out.strip())
    # apply the same edits locally to the source tree and compare
    open(os.path.join(src, "big.bin"), "wb").write(edited)
    os.replace(os.path.join(src, "d01/s1/f00001.dat"), os.path.join(src, "d01/renamed.dat"))
    os.replace(os.path.join(src, "d02"), os.path.join(src, "d03/d02-moved"))
    shutil.rmtree(os.path.join(src, "d04"))
    os.unlink(os.path.join(src, "d05/s0/f00005.dat"))
    open(os.path.join(src, "new.txt"), "wb").write(b"new file")
    check(rc == 0 and same_tree(src, mirror), "sync-down incremental applies edits, moves, deletes")
    amount = out.split("fetched, ")[1].split(" in")[0] if "fetched, " in out else "?"
    num, unit = (amount.split() + ["", ""])[:2]
    small = unit in ("B", "KiB") or (unit == "MiB" and float(num) < 6)
    check(rc == 0 and "2 files fetched" in out and small,
          "only the edited chunks of big.bin + the new file came down (%s of 20 MiB)" % amount)

    es, _ = c.list_all("/")
    c.post("files/delete_batch", {"entries": [{"id": e["id"]} for e in es]})
    c.post("files/empty_trash", {})
    shutil.rmtree(a.work, ignore_errors=True)
    print("%d passed, %d failed" % (PASS, FAIL))
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
