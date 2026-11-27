-- lsput.lua: streaming PUT with BLAKE3 for the language-study OpenResty server.
local ffi = require "ffi"
ffi.cdef[[
typedef struct { uint32_t cv[8]; uint64_t chunk_counter; uint8_t buf[64];
  uint8_t buf_len; uint8_t blocks_compressed; uint8_t flags; } blake3_chunk_state;
typedef struct { uint32_t key[8]; blake3_chunk_state chunk; uint8_t cv_stack_len;
  uint8_t cv_stack[55 * 32]; } blake3_hasher;
void blake3_hasher_init(blake3_hasher *self);
void blake3_hasher_update(blake3_hasher *self, const void *input, size_t input_len);
void blake3_hasher_finalize(const blake3_hasher *self, uint8_t *out, size_t out_len);
int open(const char *, int, ...); long write(int, const void *, size_t); int close(int);
]]
local C = ffi.C
local b3 = ffi.load(os.getenv("LIBBLAKE3") or "/root/ls/libblake3.so")
local DIR = os.getenv("LSDIR") or "/data/r6pi/langtest/"
local CHUNK = 65536
local M = {}

local function hex(o)
  local t = {}
  for i = 0, 31 do t[i + 1] = string.format("%02x", o[i]) end
  return table.concat(t)
end

function M.put(name)
  if name == "" or name:find("/", 1, true) or name:sub(1, 1) == "." then return ngx.exit(400) end
  local len = tonumber(ngx.var.http_content_length)
  if not len then return ngx.exit(411) end
  local sock, err = ngx.req.socket()
  if not sock then ngx.log(ngx.ERR, err); return ngx.exit(500) end
  local tmp = DIR .. name .. ".part"
  -- write(2) through the FFI, one call per chunk as in Go/Nim. (io.write
  -- with setvbuf("no") goes through stdio, which splits unbuffered writes
  -- into BUFSIZ = 1 KB write(2) calls: 3x the CPU and read-modify-write on
  -- HAMMER2.) O_WRONLY|O_CREAT|O_TRUNC = 0x601 on DragonFly.
  local fd = C.open(tmp, 0x601, ffi.new("int", 420))
  if fd < 0 then return ngx.exit(500) end
  local h, out = ffi.new("blake3_hasher"), ffi.new("uint8_t[32]")
  b3.blake3_hasher_init(h)
  local left = len
  while left > 0 do
    local data, e = sock:receive(left < CHUNK and left or CHUNK)
    if not data then C.close(fd); os.remove(tmp); ngx.log(ngx.ERR, e); return ngx.exit(400) end
    b3.blake3_hasher_update(h, data, #data)
    if C.write(fd, data, #data) ~= #data then   -- blocking write in the nginx worker
      C.close(fd); os.remove(tmp); return ngx.exit(500)
    end
    left = left - #data
  end
  C.close(fd)
  os.rename(tmp, DIR .. name)
  b3.blake3_hasher_finalize(h, out, 32)
  ngx.status = 201
  ngx.header["Content-Type"] = "application/json"
  ngx.print('{"size":', len, ',"blake3":"', hex(out), '"}')
end

return M
