---@meta
-- LuaCATS shapes of the FFI cdata that FlyNAS modules create
-- (docs/drive.md §7.2 rule 3). Type definitions only: this directory is
-- read by lua-language-server and is never deployed or required.
--
-- Each class mirrors a C type declared with ffi.cdef in exactly one owner
-- module; keep the two in step when the C side changes.

-- Owner: lua/drive/fsio.lua (BLAKE3 1.5.4, src/blake3/blake3.h).
-- Opaque here: Lua code only copies its bytes (ffi.copy / ffi.string).
---@class blake3_hasher: ffi.cdata*

-- Owner: lua/drive/fsio.lua. The on-disk tus "<id>.st" record:
-- struct { char magic[8]; int64_t offset; int64_t chunk_start;
--          blake3_hasher h; fastcdc_state cdc; }
---@class drive_tus_state: ffi.cdata*
---@field magic ffi.cdata* char[8], "DRT1v154"
---@field offset ffi.cdata*|integer int64_t; read back with tonumber()
---@field chunk_start ffi.cdata*|integer int64_t
---@field h blake3_hasher
---@field cdc fastcdc_state

-- Owner: lua/drive/chunker.lua (src/fastcdc/fastcdc.h).
---@class fastcdc_state: ffi.cdata*
---@field fp ffi.cdata* uint64_t gear hash
---@field pos ffi.cdata* uint64_t bytes of the current chunk so far

-- Owner: lua/drive/store.lua (struct timeval for gettimeofday).
---@class drive_timeval: ffi.cdata*
---@field tv_sec ffi.cdata* int64_t
---@field tv_usec integer long

-- Owner: lua/util/db.lua (sqlite3.h). Opaque handles.
---@class sqlite3: ffi.cdata*
---@class sqlite3_stmt: ffi.cdata*
