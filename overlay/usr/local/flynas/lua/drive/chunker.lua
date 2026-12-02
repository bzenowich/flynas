-- drive/chunker.lua: FastCDC chunking (src/fastcdc, libfastcdc.so) and the
-- manifest packing of docs/drive-api.md §9. Owner of the fastcdc FFI
-- binding; its cdata shape is in types/ffi.lua.
--
--   local c = chunker.new()
--   for each piece (a string, or a uint8_t pointer + length):
--       for _, e in ipairs(c:update(piece[, n])) do
--           -- a chunk ends e bytes into this piece
--       end
--   local last = c:finish()      -- length of the final chunk, 0 if none
--
-- Like drive/fsio.lua, nothing here uses ngx.*, so it can run in a worker
-- thread; a chunker object lives within one call (it is cdata).
local ffi = require("ffi")

ffi.cdef[[
typedef struct { uint64_t fp; uint64_t pos; } fastcdc_state;
void fastcdc_init(fastcdc_state *s);
size_t fastcdc_update(fastcdc_state *s, const uint8_t *buf, size_t len,
    size_t *cuts, size_t ncap);
uint64_t fastcdc_finish(fastcdc_state *s);
size_t fastcdc_state_size(void);
]]

local lib = ffi.load("fastcdc")
assert(tonumber(lib.fastcdc_state_size()) == ffi.sizeof("fastcdc_state"),
    "libfastcdc: fastcdc_state size mismatch")

local NCAP = 64
local CUTS = ffi.new("size_t[?]", NCAP) -- scratch; update() does not yield

local _M = {
    MIN = 262144,     -- protocol constants, drive-api.md §9.1
    AVG = 1048576,
    MAX = 4194304,
}

---@class drive.Chunker
---@field st fastcdc_state
local Chunker = {}
Chunker.__index = Chunker

---@return drive.Chunker
function _M.new()
    local st = ffi.new("fastcdc_state") --[[@as fastcdc_state]]
    lib.fastcdc_init(st)
    return setmetatable({ st = st }, Chunker)
end

---Feed the next piece of the stream. Returns the chunk ends inside it, as
---byte counts from the start of the piece (1..n), in order.
---@param data string|ffi.cdata* a string, or a uint8_t pointer with n
---@param n? integer length when data is a pointer (default #data)
---@return integer[]
function Chunker:update(data, n)
    local len = n or #(data --[[@as string]])
    local p = ffi.cast("const uint8_t *", data)
    local ends, off = {}, 0
    while true do
        local k = tonumber(lib.fastcdc_update(self.st, p + off, len - off, CUTS, NCAP)) --[[@as integer]]
        for i = 0, k - 1 do ends[#ends + 1] = off + tonumber(CUTS[i]) end
        if k < NCAP then break end
        off = off + tonumber(CUTS[k - 1])
    end
    return ends
end

---End of stream: the final chunk's length (0 when the stream ended on a
---cut or was empty). The chunker is reset and can start a new stream.
---@return integer
function Chunker:finish()
    return tonumber(lib.fastcdc_finish(self.st)) --[[@as integer]]
end

---Reset a fastcdc_state that lives inside another struct (drive/fsio.lua's
---tus state).
---@param st fastcdc_state
function _M.init_state(st)
    lib.fastcdc_init(st)
end

---Scan n bytes at p with state st: the byte count up to and including the
---next cut, or nil when no chunk ends inside (all n bytes consumed).
---@param st fastcdc_state
---@param p ffi.cdata* const uint8_t *
---@param n integer
---@return integer?
function _M.next_cut(st, p, n)
    if lib.fastcdc_update(st, p, n, CUTS, 1) == 1 then return tonumber(CUTS[0]) --[[@as integer]] end
    return nil
end

---Packed manifest (drive-api.md §9.3): per chunk, 32 raw BLAKE3 bytes then
---the length as a little-endian uint32. Its BLAKE3 is the content hash.
---@param chunks {[1]: string, [2]: integer}[] {hex hash, length} in file order
---@return string
function _M.pack_manifest(chunks)
    local t = {}
    for i, c in ipairs(chunks) do
        local len = c[2]
        t[i] = c[1]:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end) ..
            string.char(len % 256, math.floor(len / 256) % 256,
                math.floor(len / 65536) % 256, math.floor(len / 16777216) % 256)
    end
    return table.concat(t)
end

return _M
