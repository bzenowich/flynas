-- sqlbench.lua DBFILE: the same SQLite workload from LuaJIT via the FFI (libsqlite3.so).
local ffi = require "ffi"
ffi.cdef[[
typedef struct sqlite3 sqlite3; typedef struct sqlite3_stmt sqlite3_stmt;
int sqlite3_open(const char*, sqlite3**); int sqlite3_exec(sqlite3*, const char*, void*, void*, char**);
int sqlite3_prepare_v2(sqlite3*, const char*, int, sqlite3_stmt**, const char**);
int sqlite3_bind_int64(sqlite3_stmt*, int, int64_t); int sqlite3_bind_text(sqlite3_stmt*, int, const char*, int, intptr_t);
int sqlite3_bind_blob(sqlite3_stmt*, int, const void*, int, intptr_t); int sqlite3_step(sqlite3_stmt*);
int sqlite3_reset(sqlite3_stmt*); int64_t sqlite3_column_int64(sqlite3_stmt*, int);
typedef struct { long s; long ns; } ts_t; int clock_gettime(int, ts_t *);
]]
local L = ffi.load("sqlite3")
local ts = ffi.new("ts_t")
local function now() ffi.C.clock_gettime(4, ts) return tonumber(ts.s) + tonumber(ts.ns) / 1e9 end
local pdb = ffi.new("sqlite3*[1]"); assert(L.sqlite3_open(arg[1], pdb) == 0); local db = pdb[0]
L.sqlite3_exec(db, "pragma journal_mode=wal; pragma synchronous=normal; create table if not exists f(id integer primary key, name text, size int, hash blob)", nil, nil, nil)
local p = ffi.new("sqlite3_stmt*[1]")
L.sqlite3_prepare_v2(db, "insert into f(name,size,hash) values(?,?,?)", -1, p, nil); local ins = p[0]
L.sqlite3_prepare_v2(db, "select size from f where id=?", -1, p, nil); local sel = p[0]
local h = "0123456789abcdef0123456789abcdef"
local t = now()
L.sqlite3_exec(db, "begin", nil, nil, nil)
for i = 0, 19999 do
  local n = "file" .. i
  L.sqlite3_bind_text(ins, 1, n, #n, -1); L.sqlite3_bind_int64(ins, 2, i); L.sqlite3_bind_blob(ins, 3, h, 32, -1)
  assert(L.sqlite3_step(ins) == 101); L.sqlite3_reset(ins)
end
L.sqlite3_exec(db, "commit", nil, nil, nil)
local a = now() - t; t = now(); local s = 0
for i = 0, 19999 do
  L.sqlite3_bind_int64(sel, 1, i + 1)
  if L.sqlite3_step(sel) == 100 then s = s + tonumber(L.sqlite3_column_int64(sel, 0)) end
  L.sqlite3_reset(sel)
end
print(string.format("insert 20000 in tx: %d ms; 20000 point selects: %d ms (%d)", a * 1000, (now() - t) * 1000, s))
