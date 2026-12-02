#!/usr/bin/env python3
"""ref_cdc.py VECTORS GEAR_H: an independent reference for the Drive chunker.

Written from the definition in docs/drive-api.md §9 (the one-shot form, not
the C streaming code): regenerates each vector's input from its segments and
checks that the cut points (chunk offsets and lengths) match vectors.txt.
Python has no BLAKE3, so chunk and manifest hashes are checked by the C and
LuaJIT checkers only. Slow (pure Python): about half a minute.
"""
import re
import struct
import sys

MIN, AVG, MAX = 256 * 1024, 1024 * 1024, 4 * 1024 * 1024
MASK_S = 0xFFFFFC0000000000  # top 22 bits
MASK_L = 0xFFFFC00000000000  # top 18 bits
M64 = (1 << 64) - 1


def load_gear(path):
    vals = [int(h, 16) for h in re.findall(r"0x([0-9a-f]{16})ull", open(path).read())]
    assert len(vals) == 256, len(vals)
    return vals


def xorshift32_bytes(seed, n):
    out = bytearray()
    x = seed
    words = (n + 3) // 4
    for _ in range(words):
        x ^= (x << 13) & 0xFFFFFFFF
        x ^= x >> 17
        x ^= (x << 5) & 0xFFFFFFFF
        out += struct.pack("<I", x)
    return bytes(out[:n])


def build_input(segs):
    parts = []
    for s in segs:
        if s[0] == "prng":
            seed, skip, ln = s[1:]
            parts.append(xorshift32_bytes(seed, skip + ln)[skip:])
        else:
            parts.append(bytes([s[1]]) * s[2])
    return b"".join(parts)


def cut(data, start, gear):
    """Length of the chunk starting at data[start:] (drive-api.md §9.2)."""
    n = len(data) - start
    if n <= MIN:
        return n
    end = min(n, MAX)
    normal = min(AVG, end)
    fp = 0
    i = MIN
    while i < normal:
        fp = ((fp << 1) + gear[data[start + i]]) & M64
        i += 1
        if fp & MASK_S == 0:
            return i
    while i < end:
        fp = ((fp << 1) + gear[data[start + i]]) & M64
        i += 1
        if fp & MASK_L == 0:
            return i
    return end


def chunks(data, gear):
    out, off = [], 0
    while off < len(data):
        n = cut(data, off, gear)
        out.append((off, n))
        off += n
    return out


def read_vectors(path):
    v = None
    for line in open(path):
        w = line.split()
        if not w or w[0].startswith("#"):
            continue
        if w[0] == "vector":
            v = {"name": w[1], "segs": [], "chunks": []}
        elif w[0] == "prng":
            v["segs"].append(("prng", int(w[1]), int(w[2]), int(w[3])))
        elif w[0] == "fill":
            v["segs"].append(("fill", int(w[1]), int(w[2])))
        elif w[0] == "chunk":
            v["chunks"].append((int(w[1]), int(w[2])))
        elif w[0] == "end":
            yield v


def main():
    gear = load_gear(sys.argv[2])
    fails = n = 0
    for v in read_vectors(sys.argv[1]):
        n += 1
        got = chunks(build_input(v["segs"]), gear)
        ok = got == v["chunks"]
        fails += not ok
        print("ref %-16s %3d chunks  %s" % (v["name"], len(got), "ok" if ok else "FAIL"))
    print("ref: %d vectors, %d failed" % (n, fails))
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
