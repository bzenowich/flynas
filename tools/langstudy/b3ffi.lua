-- b3ffi.lua SECS [SOPATH]: BLAKE3 C+NEON through the LuaJIT FFI.
-- Measures MB/s for one 8 MB update, 64 KB updates (cdata buffer and Lua
-- string, as cosocket receive() returns), and the per-call FFI cost.
local ffi = require "ffi"
ffi.cdef[[
typedef struct { uint32_t cv[8]; uint64_t chunk_counter; uint8_t buf[64];
  uint8_t buf_len; uint8_t blocks_compressed; uint8_t flags; } blake3_chunk_state;
typedef struct { uint32_t key[8]; blake3_chunk_state chunk; uint8_t cv_stack_len;
  uint8_t cv_stack[55 * 32]; } blake3_hasher;
void blake3_hasher_init(blake3_hasher *self);
void blake3_hasher_update(blake3_hasher *self, const void *input, size_t input_len);
void blake3_hasher_finalize(const blake3_hasher *self, uint8_t *out, size_t out_len);
typedef struct { long s; long ns; } ts_t;
int clock_gettime(int, ts_t *);
]]
local b3 = ffi.load(arg[2] or "/root/ls/libblake3.so")
local secs = tonumber(arg[1] or 3)
local ts = ffi.new("ts_t")
local function now() ffi.C.clock_gettime(4, ts) return tonumber(ts.s) + tonumber(ts.ns) / 1e9 end
local h, out = ffi.new("blake3_hasher"), ffi.new("uint8_t[32]")
b3.blake3_hasher_init(h); b3.blake3_hasher_update(h, "abc", 3); b3.blake3_hasher_finalize(h, out, 32)
print(string.format("blake3(abc)=%02x%02x%02x%02x (want 6437b3ac)", out[0], out[1], out[2], out[3]))

local MB8 = 8388608
local big = ffi.new("uint8_t[?]", MB8); ffi.fill(big, MB8, 0x5a)
local str = string.rep("Z", 65536)
local function run(name, chunk, src)
  local t0, n = now(), 0
  while now() - t0 < secs do
    b3.blake3_hasher_init(h)
    for off = 0, (MB8) - chunk, chunk do
      if src then b3.blake3_hasher_update(h, src, chunk) else b3.blake3_hasher_update(h, big + off, chunk) end
    end
    b3.blake3_hasher_finalize(h, out, 32); n = n + 1
  end
  local dt = now() - t0
  print(string.format("%-28s %7.1f MB/s", name, n * 8 * 1.048576 / dt))
end
run("8MB update (cdata)", MB8)
run("64KB updates (cdata)", 65536)
run("64KB updates (Lua string)", 65536, str)
run("4KB updates (cdata)", 4096)
-- pure call overhead: zero-length update
local N, t0 = 20000000, now()
for i = 1, N do b3.blake3_hasher_update(h, big, 0) end
local dt = now() - t0
print(string.format("ffi call, 0-byte update      %7.1f ns/call", dt / N * 1e9))
