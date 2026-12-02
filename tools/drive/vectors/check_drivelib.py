#!/usr/bin/env python3
"""check_drivelib.py: tools/drive/drivelib.py (the Python client's ctypes
chunker + hasher) against vectors.txt, feeding each input whole and in
odd-sized pieces."""
import os, struct, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import drivelib as d


def xorshift(seed, skip, n):
    x, out = seed, bytearray()
    while len(out) < skip + n:
        x ^= (x << 13) & 0xFFFFFFFF
        x ^= x >> 17
        x ^= (x << 5) & 0xFFFFFFFF
        out += struct.pack("<I", x)
        if len(out) > skip + n + 4 and len(out) > 1 << 26:
            break
    return bytes(out[skip:skip + n])


def vectors(path):
    v = None
    for line in open(path):
        w = line.split()
        if not w or w[0].startswith("#"):
            continue
        if w[0] == "vector":
            v = {"name": w[1], "data": bytearray(), "chunks": []}
        elif w[0] == "prng":
            v["data"] += xorshift(int(w[1]), int(w[2]), int(w[3]))
        elif w[0] == "fill":
            v["data"] += bytes([int(w[1])]) * int(w[2])
        elif w[0] == "chunk":
            v["chunks"].append((w[3], int(w[2])))
        elif w[0] == "manifest":
            v["manifest"] = w[1]
        elif w[0] == "file":
            v["file"] = w[1]
        elif w[0] == "end":
            yield v


ok = bad = 0
for v in vectors(os.path.join(os.path.dirname(os.path.abspath(__file__)), "vectors.txt")):
    data = bytes(v["data"])
    good = d.chunk_bytes(data) == v["chunks"] and d.manifest_hash(v["chunks"]) == v["manifest"] \
        and d.blake3_hex(data) == v["file"]
    for piece in (1000003, 65536 + 7):
        c = d.Chunker()
        got = []
        for i in range(0, len(data), piece):
            got += c.feed(data[i:i + piece])
        got += c.finish()
        good = good and got == v["chunks"]
    print(("PASS " if good else "FAIL ") + v["name"])
    ok, bad = ok + good, bad + (not good)
print("%d passed, %d failed" % (ok, bad))
sys.exit(1 if bad else 0)
