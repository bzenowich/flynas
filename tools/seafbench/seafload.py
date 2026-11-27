#!/usr/bin/env python3
"""Seafile stress client: N concurrent clients randomly reading and writing
files of various sizes in one library, continuously, through the Seafile
web API (the path the browser and the desktop client's HTTP sync use).

  seafload.py URL COOKIES.json [--clients 10] [--secs 900] [--read 0.6]
              [--files 40] [--max-gb 14] [--out DIR]

COOKIES.json is a Seahub session (tools/uitest/seafile-session.mjs).  Each
client owns /cN in the library "seafbench" and a pool of --files names; a
write uploads fresh random bytes (replace), a read downloads a file the
client wrote and checks its SHA-256 against the last upload.  Seafile keeps
old versions until its GC runs, so stored data only grows: --max-gb stops
the run when that much has been uploaded.  Writes ops.csv (one row per op)
and summary.json to --out.
"""
import argparse, csv, hashlib, json, os, random, sys, threading, time
import requests

SIZES = [  # (bytes, weight)
    (4 << 10, 30), (64 << 10, 25), (512 << 10, 20),
    (4 << 20, 15), (32 << 20, 8), (128 << 20, 2),
]

class Run:
    def __init__(self, a):
        self.a = a
        self.lock = threading.Lock()
        self.rows = []
        self.up = 0      # bytes uploaded
        self.down = 0    # bytes downloaded
        self.stop = threading.Event()
        self.t0 = time.time()

    def record(self, row):
        with self.lock:
            self.rows.append(row)
            if row["ok"]:
                if row["op"] == "write":
                    self.up += row["size"]
                else:
                    self.down += row["size"]
            if self.up >= self.a.max_gb * (1 << 30):
                self.stop.set()

def session(base, cookies):
    s = requests.Session()
    for c in cookies:
        s.cookies.set(c["name"], c["value"], path=c.get("path", "/"))
    csrf = next((c["value"] for c in cookies if c["name"] in ("csrftoken", "sfcsrftoken")), "")
    s.headers.update({"X-CSRFToken": csrf, "Referer": base})
    return s

def api_url(s, url, **kw):
    r = s.get(url, timeout=60, **kw)
    r.raise_for_status()
    return r.json() if r.headers.get("content-type", "").startswith("application/json") else r.text.strip('"')

def setup(base, cookies, nclients):
    s = session(base, cookies)
    repos = s.get(base + "api2/repos/", timeout=60).json()
    rid = next((r["id"] for r in repos if r["name"] == "seafbench"), None)
    if rid is None:
        r = s.post(base + "api2/repos/", data={"name": "seafbench", "desc": "stress test"}, timeout=60)
        r.raise_for_status()
        rid = r.json()["repo_id"]
    for i in range(nclients):
        s.post(base + "api2/repos/%s/dir/?p=/c%d" % (rid, i), data={"operation": "mkdir"}, timeout=60)
    return rid

def client(run, i, base, cookies, rid):
    a = run.a
    rng = random.Random(1000 + i)
    s = session(base, cookies)
    have = {}   # name -> (size, sha256)
    weights = [w for _, w in SIZES]
    while not run.stop.is_set() and time.time() - run.t0 < a.secs:
        write = not have or rng.random() >= a.read
        name = "f%02d" % rng.randrange(a.files) if write else rng.choice(list(have))
        t = time.time()
        row = {"t": round(t - run.t0, 3), "client": i, "op": "write" if write else "read",
               "name": name, "size": 0, "secs": 0, "ok": 0, "err": ""}
        try:
            if write:
                size = rng.choices([b for b, _ in SIZES], weights)[0]
                data = os.urandom(size)
                link = api_url(s, base + "api2/repos/%s/upload-link/?p=/c%d" % (rid, i))
                r = s.post(link + "?ret-json=1", timeout=600,
                           files={"file": (name, data)},
                           data={"parent_dir": "/c%d" % i, "replace": "1"})
                r.raise_for_status()
                have[name] = (size, hashlib.sha256(data).hexdigest())
                row["size"] = size
            else:
                size, want = have[name]
                link = api_url(s, base + "api2/repos/%s/file/?p=/c%d/%s&reuse=1" % (rid, i, name))
                h = hashlib.sha256()
                got = 0
                with s.get(link, stream=True, timeout=600) as r:
                    r.raise_for_status()
                    for chunk in r.iter_content(1 << 20):
                        h.update(chunk)
                        got += len(chunk)
                row["size"] = got
                if got != size or h.hexdigest() != want:
                    raise RuntimeError("MISMATCH %s: %d bytes, want %d" % (name, got, size))
            row["ok"] = 1
        except Exception as e:
            row["err"] = str(e)[:200]
            time.sleep(1)
        row["secs"] = round(time.time() - t, 4)
        run.record(row)

def progress(run):
    last_up = last_down = 0
    last_n = 0
    while not run.stop.wait(10):
        with run.lock:
            n, up, down = len(run.rows), run.up, run.down
            errs = sum(1 for r in run.rows[last_n:] if not r["ok"])
        el = time.time() - run.t0
        print("%5.0fs ops %6d (+%4d, %d err)  up %6.1f MB/s  down %6.1f MB/s  total up %.2f GB" % (
            el, n, n - last_n, errs, (up - last_up) / 10e6, (down - last_down) / 10e6, up / 2**30), flush=True)
        last_up, last_down, last_n = up, down, n
        if el > run.a.secs + 5:
            break

def main():
    p = argparse.ArgumentParser()
    p.add_argument("url"); p.add_argument("cookies")
    p.add_argument("--clients", type=int, default=10)
    p.add_argument("--secs", type=int, default=900)
    p.add_argument("--read", type=float, default=0.6)
    p.add_argument("--files", type=int, default=40)
    p.add_argument("--max-gb", type=float, default=14)
    p.add_argument("--out", default=".")
    p.add_argument("--size", type=int, default=0, help="fixed file size in bytes instead of the mix")
    a = p.parse_args()
    if a.size:
        SIZES[:] = [(a.size, 1)]
    base = a.url if a.url.endswith("/") else a.url + "/"
    cookies = json.load(open(a.cookies))
    rid = setup(base, cookies, a.clients)
    print("library seafbench %s, %d clients, %d s, read share %.0f%%" % (rid, a.clients, a.secs, a.read * 100), flush=True)
    run = Run(a)
    ths = [threading.Thread(target=client, args=(run, i, base, cookies, rid), daemon=True) for i in range(a.clients)]
    pr = threading.Thread(target=progress, args=(run,), daemon=True)
    print("start %d" % int(run.t0), flush=True)
    for t in ths: t.start()
    pr.start()
    for t in ths: t.join()
    run.stop.set()
    t1 = time.time()
    os.makedirs(a.out, exist_ok=True)
    with open(os.path.join(a.out, "ops.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(run.rows[0].keys()))
        w.writeheader(); w.writerows(run.rows)
    summ = {"start": int(run.t0), "end": int(t1), "secs": round(t1 - run.t0, 1),
            "clients": a.clients, "ops": len(run.rows),
            "errors": sum(1 for r in run.rows if not r["ok"]),
            "mismatches": sum(1 for r in run.rows if "MISMATCH" in r["err"]),
            "up_gb": round(run.up / 2**30, 3), "down_gb": round(run.down / 2**30, 3),
            "up_mbs": round(run.up / (t1 - run.t0) / 1e6, 2), "down_mbs": round(run.down / (t1 - run.t0) / 1e6, 2)}
    by = {}
    for r in run.rows:
        if r["ok"]:
            by.setdefault((r["op"], r["size"] if r["op"] == "write" else
                           min(SIZES, key=lambda s: abs(s[0] - r["size"]))[0]), []).append(r["secs"])
    lat = {}
    for (op, size), v in sorted(by.items()):
        v.sort()
        lat["%s %dK" % (op, size >> 10)] = {"n": len(v), "p50": v[len(v) // 2], "p95": v[int(len(v) * .95)],
                                            "max": v[-1], "mbs": round(size * len(v) / sum(v) / 1e6, 2)}
    summ["latency"] = lat
    json.dump(summ, open(os.path.join(a.out, "summary.json"), "w"), indent=1)
    print(json.dumps(summ, indent=1))
    errs = [r for r in run.rows if not r["ok"]]
    for r in errs[:10]:
        print("ERR", r)

if __name__ == "__main__":
    main()
