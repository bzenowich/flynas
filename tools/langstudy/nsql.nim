# SQLite from Nim: amalgamation compiled in, db_connector/sqlite3 low-level API.
import std/[os, monotimes, times]
const sq = "/home/bz/code/flynas/dfly/tools/ports/flynas-pi/build/sqlite-autoconf-3460100"
{.compile(sq & "/sqlite3.c", "-O2 -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION").}
{.passC: "-I" & sq.}
type Db = ptr object
type Stmt = ptr object
{.push importc, header: "sqlite3.h".}
proc sqlite3_open(f: cstring, db: var Db): cint
proc sqlite3_exec(db: Db, s: cstring, cb, arg, err: pointer): cint
proc sqlite3_prepare_v2(db: Db, s: cstring, n: cint, st: var Stmt, tail: pointer): cint
proc sqlite3_bind_int64(st: Stmt, i: cint, v: int64): cint
proc sqlite3_bind_text(st: Stmt, i: cint, v: cstring, n: cint, d: pointer): cint
proc sqlite3_bind_blob(st: Stmt, i: cint, v: pointer, n: cint, d: pointer): cint
proc sqlite3_step(st: Stmt): cint
proc sqlite3_reset(st: Stmt): cint
proc sqlite3_column_int64(st: Stmt, i: cint): int64
{.pop.}
var db: Db
doAssert sqlite3_open(cstring paramStr(1), db) == 0
discard sqlite3_exec(db, "pragma journal_mode=wal; pragma synchronous=normal; create table if not exists f(id integer primary key, name text, size int, hash blob)", nil, nil, nil)
var ins, sel: Stmt
discard sqlite3_prepare_v2(db, "insert into f(name,size,hash) values(?,?,?)", -1, ins, nil)
discard sqlite3_prepare_v2(db, "select size from f where id=?", -1, sel, nil)
let h = "0123456789abcdef0123456789abcdef"
var t = getMonoTime()
discard sqlite3_exec(db, "begin", nil, nil, nil)
for i in 0 ..< 20000:
  let n = "file" & $i
  discard sqlite3_bind_text(ins, 1, cstring n, -1, cast[pointer](-1))
  discard sqlite3_bind_int64(ins, 2, i)
  discard sqlite3_bind_blob(ins, 3, unsafeAddr h[0], 32, cast[pointer](-1))
  doAssert sqlite3_step(ins) == 101
  discard sqlite3_reset(ins)
discard sqlite3_exec(db, "commit", nil, nil, nil)
let a = getMonoTime() - t
t = getMonoTime()
var s = 0'i64
for i in 0 ..< 20000:
  discard sqlite3_bind_int64(sel, 1, i + 1)
  if sqlite3_step(sel) == 100: s += sqlite3_column_int64(sel, 0)
  discard sqlite3_reset(sel)
echo "insert 20000 in tx: ", a.inMilliseconds, " ms; 20000 point selects: ", (getMonoTime() - t).inMilliseconds, " ms (", s, ")"
