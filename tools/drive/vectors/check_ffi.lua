-- check_ffi.lua VECTORS: check lua/drive/chunker.lua (libfastcdc.so) and
-- drive/fsio.lua's BLAKE3 against the Drive chunking test vectors.
-- Runs on the box (h2dev or the Pi), after bin/deploy installed the libs:
--   luajit check_ffi.lua vectors.txt     (run-ffi.sh does the copying)
package.path = "/usr/local/flynas/lua/?.lua;" .. package.path
local ffi = require("ffi")
local bit = require("bit")
local chunker = require("drive.chunker")
local fsio = require("drive.fsio")

-- xorshift32 words written as int32 (little-endian hosts: x86_64, arm64);
-- bytes [skip, skip+len) of the stream go to buf + o
local function xs32_fill(buf, o, seed, skip, len)
    local nw = math.floor((skip + len + 3) / 4)
    local w = ffi.new("int32_t[?]", nw + 1)
    local x = bit.tobit(seed)
    for i = 0, nw - 1 do
        x = bit.bxor(x, bit.lshift(x, 13))
        x = bit.bxor(x, bit.rshift(x, 17))
        x = bit.bxor(x, bit.lshift(x, 5))
        w[i] = x
    end
    ffi.copy(buf + o, ffi.cast("uint8_t *", w) + skip, len)
    return o + len
end

local function build(v)
    local tot = 0
    for _, s in ipairs(v.segs) do tot = tot + s.len end
    local buf = ffi.new("uint8_t[?]", math.max(tot, 1))
    local o = 0
    for _, s in ipairs(v.segs) do
        if s.kind == "prng" then
            o = xs32_fill(buf, o, s.seed, s.skip, s.len)
        else
            ffi.fill(buf + o, s.len, s.byte); o = o + s.len
        end
    end
    return buf, tot
end

-- chunk ends (absolute offsets) feeding pieces of `step` bytes
local function ends_of(buf, n, step)
    local c, ends, at = chunker.new(), {}, 0
    while at < n do
        local piece = math.min(step, n - at)
        for _, e in ipairs(c:update(buf + at, piece)) do ends[#ends + 1] = at + e end
        at = at + piece
    end
    if c:finish() > 0 then ends[#ends + 1] = n end
    return ends
end

local vecs, v = {}, nil
for line in io.lines(arg[1]) do
    local w = {}
    for x in line:gmatch("%S+") do w[#w + 1] = x end
    local k = w[1]
    if k == "vector" then v = { name = w[2], segs = {}, chunks = {} }
    elseif k == "prng" then
        v.segs[#v.segs + 1] = { kind = "prng", seed = tonumber(w[2]), skip = tonumber(w[3]), len = tonumber(w[4]) }
    elseif k == "fill" then
        v.segs[#v.segs + 1] = { kind = "fill", byte = tonumber(w[2]), len = tonumber(w[3]) }
    elseif k == "chunk" then
        v.chunks[#v.chunks + 1] = { off = tonumber(w[2]), len = tonumber(w[3]), hex = w[4] }
    elseif k == "manifest" then v.manifest = w[2]
    elseif k == "file" then v.file = w[2]
    elseif k == "end" then vecs[#vecs + 1] = v
    end
end

local fails = 0
for _, vec in ipairs(vecs) do
    local buf, n = build(vec)
    local ok = fsio.blake3_hex(buf, n) == vec.file
    for _, step in ipairs({ math.max(n, 1), 65536, 1000003 }) do
        local ends = ends_of(buf, n, step)
        ok = ok and #ends == #vec.chunks
        local list, off = {}, 0
        for i, e in ipairs(ends) do
            local c = vec.chunks[i]
            local h = fsio.blake3_hex(buf + off, e - off)
            ok = ok and c ~= nil and c.off == off and c.len == e - off and c.hex == h
            list[i] = { h, e - off }
            off = e
        end
        local man = chunker.pack_manifest(list)
        ok = ok and fsio.blake3_hex(man) == vec.manifest
    end
    if not ok then fails = fails + 1 end
    print(string.format("ffi %-16s %9d bytes %3d chunks  %s", vec.name, n, #vec.chunks, ok and "ok" or "FAIL"))
end
print(string.format("ffi: %d vectors, %d failed", #vecs, fails))
os.exit(fails == 0 and 0 or 1)
