# File server language: Go vs LuaJIT/OpenResty vs Nim

Status 2026-11-27; **decided 2026-12-01**: the file server is built inside
FlyNAS's existing OpenResty, in LuaJIT, with the hot loops (BLAKE3, file
writes) in C called through the FFI, as recommended in §1. The code layout
and type checking it follows are in `docs/drive.md` §7.

This study picks the implementation language for the
file server of the on-prem "Google Drive" facsimile: 10–50 users, a browser
and phone web UI, a REST API, running natively on the Raspberry Pi 4
(DragonFly arm64, 4× Cortex-A72 at 1.2 GHz, 8 GB, GbE, NEON, no SHA
instructions). The planned design has SQLite metadata keyed by file ID, a
changes feed, tus resumable uploads, BLAKE3 computed during upload,
sendfile/Range downloads, streaming folder zip, thumbnails, and WebDAV
later. Files live as plain files on HAMMER2 RAID6 at `/data/r6pi`.

Every number below is labelled **measured** (taken on the Pi in this study,
or in an earlier one where noted) or **estimated**.

Spike sources are in `tools/langstudy/` (see §8). Earlier context:
`docs/go-dragonfly-arm64.md` (the Go port), `tools/seafbench/`.

## 1. Summary and recommendation

**Recommendation: build the file server inside the existing OpenResty, in
LuaJIT, with the hot loops in C called through the FFI (BLAKE3-NEON,
SQLite, zip/deflate, image decode and resize). nginx serves every download
itself (internal redirect, sendfile, Range). Keep Nim as the planned
escape hatch for any CPU-heavy or blocking piece that outgrows Lua
(thumbnails, zip, and a data-path worker if disk stalls hurt). Don't use
Go.**

The reasons, in order of weight:

1. **Performance doesn't separate the candidates. Integration does.** All
   three reach GbE wire speed on downloads from cache (118–119 MB/s,
   measured) and on uploads to tmpfs (114–118 MB/s, measured). On uploads
   to the array, all three are capped by the array (45–72 MB/s, measured,
   noisy). Server CPU per uploaded MB is Nim 9–11 ms, LuaJIT 11–12 ms and
   Go 15–17 ms (measured). Any of them leaves at least 2.5 of the 4 cores
   free at the array's speed.
2. **A separate Go or Nim server pays for an extra hop behind nginx.** TLS,
   sign-on and the session cookie all live in OpenResty. Proxying through
   nginx to a separate server costs about **+4 ms/MB of nginx CPU and
   about +8–9 ms/MB of system CPU** (measured, nginx → nimsrv over
   loopback). That is roughly as much as the whole upload path of the
   server itself. Downloads can avoid the hop with X-Accel-Redirect;
   uploads cannot, unless the separate server also terminates TLS itself.
   OpenResty pays none of this. It already has sendfile, Range, auth, the
   sessions table and the SQLite FFI wrapper (`lua/util/db.lua`).
3. **The FFI cost is negligible.** A BLAKE3 update called from LuaJIT costs
   14.8 ns per call, against 12.1 ns from C (measured). Hashing runs at
   292–308 MB/s per core through the FFI, the same as C and Nim (measured).
   SQLite through the FFI runs within 7% of C (measured).
4. **Go is the most expensive language to *own* here,** despite having the
   best libraries. It needs a private toolchain port (runtime asm, which
   must be re-based on every Go release), a patched `golang.org/x/sys`
   (proved necessary in this study: ncruces/go-sqlite3 needs it), and has
   no cgo. Without cgo it gets no BLAKE3-NEON (pure-Go BLAKE3 runs at
   100 MB/s per core, a third of C), no libvips/libjpeg-turbo, and a SQLite
   that is 5× slower than C (wasm2go translation, measured). modernc's
   SQLite doesn't build for dragonfly/arm64 at all.
5. **Nim ported for free, but its ecosystem is thin.** Hello world,
   threads under ORC, std/posix, sendfile and std/sysrand all worked with
   **zero patches** (`--os:dragonfly --cpu:arm64` plus our cross cc).
   chronos needed a 1-line fix. Nim had the lowest CPU in every test. But
   Nim has no WebDAV server, no tus server and no OIDC library. The pool of
   people who can maintain it is the smallest of the three. It would also
   be a second runtime next to OpenResty, which brings back the hop in
   point 2.
6. **"One language for front and back end" doesn't pay much in Nim.** The
   phone file manager should be plain HTML/JS (an earlier conclusion). Nim
   compiled to JS works, but it is 16 KB for a trivial list without
   std/json, 93 KB with std/json, and 170 KB for a Karax hello world (all
   unminified, measured). Its strings aren't JS strings, so every JSON or
   DOM boundary needs `cstring`. What would really be shared is the type
   definitions of a handful of API records. Nim→wasm32 can link into the
   Clay UI (it works, see §5.3), but nothing in the file server needs that.

**The main risk of the recommendation is blocking file I/O in the nginx
workers.** A `write(2)` that waits on HAMMER2 (measured: workers sat in
`biord` during array uploads) stalls every other request on that worker,
including the admin UI. The mitigations, in order:

- Use tus with modest chunk sizes, so that no single request holds a
  worker for long.
- Use `ngx.run_worker_thread` (available in OpenResty 1.25.3.1) or nginx
  `aio threads` for the write. This was not measured.
- If both fall short, move the PUT/PATCH body path into a small Nim (or C)
  data-path service. nginx would proxy only the upload to it, with
  `proxy_request_buffering off`, accepting the ~9 ms/MB system cost
  measured above.

This is the "Lua control plane + C/Nim data path" hybrid. Plan for it, but
don't build it before a measurement says it is needed.

**When Go would be the right call instead:** if the server must run
outside OpenResty (for example as a standalone app on other platforms), or
if WebDAV and tus are wanted as off-the-shelf libraries
(golang.org/x/net/webdav, tusd) more than the toolchain cost is feared.
Neither applies to a FlyNAS-integrated Drive on the Pi.

## 2. Method

- **Pi:** kernel #14 for the hashing runs, kernel #15 for the servers (the
  Pi was rebooted by another agent during the study; #15 lets EL0 read
  CNTVCT). Every load run was taken under the atomic Pi lock.
- **Background load:** the FlyNAS **seafpi VM (QEMU) was running
  throughout**. It used 6% of a CPU when the Pi was idle, but **21–77% of
  a CPU during the runs**, and the amount varied from run to run. Totals of
  system-wide busy time include it. The per-server figures (process
  TIME of the server's own processes, user+sys) do not.
- **Load client:** `tools/langstudy/lsload.c`, run **on the x86 host over
  GbE** (192.168.25.104 → .194; the coordinator corrected the brief: the
  host is wired, not on Wi-Fi). So none of the Pi's CPU goes to the
  client. It uses 8 keep-alive connections, each looping PUT or GET with
  bodies from an incompressible xorshift buffer. The array compresses, so
  the first runs with a patterned buffer measured an inflated 101–107 MB/s
  and were discarded.
- **CPU accounting:** `tools/langstudy/lsprof.sh` samples the server
  process's TIME and `kern.cp_time` over the middle 19–24 s of each 25–30 s
  run. `host-prof.sh` was not usable here: it keys threads on `ucomm`, and
  Go and Nim threads print an extra thread-name column under `ps -H`, so
  their CPU was dropped (a bug in host-prof.sh, which these numbers work
  around).
- **ms/MB** = server CPU% ÷ MB/s × 10.
- **Storage targets:** uploads went to the RAID6 array
  (`/data/r6pi/langtest`) and to a 1 GB tmpfs (`/mnt/lstmp`) to take the
  array out of the picture. Downloads came from the buffer cache (8 files
  of 8 MB).

## 3. Hashing: BLAKE3 C+NEON from each language (measured, Pi, kernel #14)

8 MB buffer, updated in 8 MB, 64 KB or 4 KB pieces. MB/s per thread (×4 =
4 threads, or 4 LuaJIT processes).

| Caller | 8 MB | 64 KB | 4 KB | 4 threads, 64 KB | 0-byte call |
|---|---|---|---|---|---|
| C (`b3chunk.c`) | 297 | 302 | 289 | 1157 | 12.1 ns |
| Nim (`b3nim.nim`, C compiled in via `{.compile.}`) | 303 | 302 | 287 | 1176 | (same C call) |
| LuaJIT FFI, cdata buffer (`b3ffi.lua`, `ffi.load` of a .so) | 295 | 292 | 269 | 4 procs: 247–297 each | 14.8 ns |
| LuaJIT FFI, Lua string (as cosocket `receive` returns) | – | 308 (hot cache) | – | 4 procs: 283–305 each | – |
| Go zeebo/blake3, pure Go (earlier study) | 100 | – | – | 360 | – |
| Go lukechampine/blake3 (earlier study) | 85 | – | – | 301 | – |

- The FFI overhead at 64 KB per chunk is 2.7 ns over C per call. That is
  about 4×10⁻⁵ ns per byte: nothing (estimated from the measured numbers).
- Go without cgo hashes at a third of the C rate. That is about 10 ms of
  CPU per MB against 3.3 ms in C (estimated from 100 vs 300 MB/s). It
  explains most of Go's higher upload CPU in §4.
- The OpenResty runtime is dynamically linked (`nginx` and `luajit` use
  `/libexec/ld-elf.so.2`; `libluajit-5.1.so`, `libsqlite3.so`), so
  `ffi.load("/path/libblake3.so")` works. There is no need to link BLAKE3
  into the nginx binary. For deployment, put `libblake3.so` in
  `/usr/local/lib` from `arm-flynas-runtime`.

## 4. Minimal servers (measured, Pi, kernel #15, client on the host over GbE)

The three servers do the same thing:

- `PUT /f/NAME` streams the body to `DIR/NAME.part` while hashing it with
  BLAKE3, renames the file into place, and returns `{"size","blake3"}`.
- `GET /f/NAME` serves the file with sendfile and supports a single Range.

All three gave identical hashes for "abc" (6437b3ac…) and for a 3 MB random
file, and passed GET and Range byte-compare checks.

| | Go `gosrv/main.go` | Nim `nimsrv.nim` | LuaJIT `ngx/lua/lsput.lua` |
|---|---|---|---|
| Lines | 94 | 146 + 22 binding | 51 Lua + 38 nginx.conf |
| Model | net/http, a goroutine per connection | 32 OS threads blocking in `accept()`, raw std/posix | 4 nginx workers; `ngx.req.socket()` cosocket, 64 KB `receive` |
| BLAKE3 | zeebo (pure Go; no cgo) | C+NEON compiled in | C+NEON via `ffi.load` |
| File write | `io.CopyBuffer` (256 KB) | `write(2)` per recv | `write(2)` through the FFI (blocking, inside the worker) |
| GET | `http.ServeContent` → sendfile (ktrace: 210 `sendfile` calls per 8 MB GET) | `sendfile(2)` | `ngx.exec` internal redirect → nginx static, sendfile |
| Binary | 5.5 MB static (stripped) | 0.5 MB static | (in the existing nginx) |

### 4.1 Results, 8 connections

| Test | Go | Nim | LuaJIT/OpenResty |
|---|---|---|---|
| PUT 8 MB → array, round A: MB/s, server CPU, ms/MB | 57.3 MB/s, 96%, **16.8** | 45.9 MB/s, 48%, **10.3** | 71.6 MB/s, 83%, **11.6** |
| PUT 8 MB → array, round B | 50.3 MB/s, 76%, **15.2** | 45.0 MB/s, 50%, **11.0** | 63.5 MB/s, 68%, **10.7** |
| PUT 8 MB → tmpfs | 113.7 MB/s, 176%, **15.5** | 118.1 MB/s, 108%, **9.2** | 117.8 MB/s, 138%, **11.7** (repeat: 11.4) |
| PUT 64 KB → tmpfs: req/s, CPU, ms/request | 1367/s, 213%, **1.55 ms** | 1754/s, 143%, **0.82 ms** | 1600/s, 196%, **1.22 ms** ¹ |
| GET 8 MB from cache: MB/s, server CPU, ms/MB | 118.4 MB/s, 19%, **1.6** | 119.1 MB/s, 4–6%, **0.3–0.5** | 119.1 MB/s, 11%, **1.0** |
| System busy (of 400%), GET | 188% | 161% | 187% |

All measured. ¹ The 27 "errors" in the Lua 64 KB run are nginx closing
connections at `keepalive_requests 1000`. The client reconnected.

Reading the table:

- **Array throughput is the array's, not the server's.** It swings between
  45 and 72 MB/s depending on the run order, the flush backlog and the VM.
  Compare CPU per MB, not MB/s.
- **Downloads are free in all three.** The kernel's sendfile does the work;
  system busy is mostly interrupt and network-stack time. The server
  process uses 0.3–1.6 ms/MB.
- **Uploads:** Nim ≈ LuaJIT < Go. Go's extra 4–6 ms/MB is about what
  pure-Go BLAKE3 costs over NEON (§3). net/http itself is no worse than
  the others (estimated).
- **LuaJIT pitfall (measured, fixed):** the first Lua version wrote with
  `io.open` + `f:setvbuf("no")`. DragonFly's stdio splits unbuffered
  writes into `BUFSIZ` = 1 KB `write(2)` calls (`lib/libc/stdio/fvwrite.c`
  "write up to BUFSIZ bytes at a time"). That cost 40–44 ms/MB and pushed
  the array to 36–38 MB/s, because 1 KB writes force read-modify-write on
  HAMMER2's 64 KB blocks (workers sampled in `biord`). Calling `write(2)`
  through the FFI fixed it. For Lua file I/O, use FFI syscalls, not `io.*`.

### 4.2 The cost of putting nginx in front of a separate server (measured, tmpfs)

nginx `proxy_pass` to nimsrv over loopback with `proxy_request_buffering
off`, `proxy_buffering off` and keep-alive upstreams (`ngx/conf/nginx.conf`
location `/p/`):

| | Direct to nimsrv | Through nginx | Added |
|---|---|---|---|
| PUT 8 MB: MB/s | 118.1 | 117.1 | |
| nimsrv CPU | 110% | 113% | |
| nginx CPU | 0% | 53% | **+4.5 ms/MB** |
| System busy | 247% | 352% | **+105% ≈ +9 ms/MB** |
| GET 8 MB: nginx CPU | 1% | 44% | **+3.7 ms/MB** |
| GET 8 MB: system busy | 166% | 263% | **+97% ≈ +8 ms/MB** |

The added system CPU includes loopback TCP on both sides and the noise
from the VM, which was 25–53% of a CPU across these runs. So read the last
column as "about 8–9 ms/MB", not as exact. For downloads,
X-Accel-Redirect removes the hop: the separate server answers with a
header and nginx sends the file (≈1 ms/MB, as the Lua GET row shows). For
uploads there is no such trick.

Projected to the RAID6 target of 120 MB/s (estimated from these
measurements):

- **OpenResty alone:** about 1.4 CPUs (11.7 ms/MB × 120).
- **Nim behind nginx:** about 1.1 + 0.55 + loopback ≈ 2.5 CPUs.
- **Go behind nginx:** about 3 CPUs.

That is on a 4-core box that also runs app VMs.

## 5. Nim on DragonFly arm64: what it took (measured)

### 5.1 Toolchain

- Nim 2.2.10 (host, choosenim). The whole cross configuration is the
  6-line `tools/langstudy/nim.cfg`: `os = dragonfly`, `cpu = arm64`,
  `cc = clang` pointed at `tools/host/ubin/cc`, and `passL = "-static
  -lpthread"`.
- **Patches to Nim itself: none.** It already knows `dragonfly`, and the
  C it generates compiles against our sysroot. What was tested on the Pi:
  - hello world;
  - `std/sysrand`: it has no DragonFly branch, falls back to
    `/dev/urandom` and works (a `getrandom(2)` branch would be nicer, but
    isn't needed);
  - `std/monotimes`, `std/locks`;
  - `createThread` with ORC (the 2.x default) on 4 and 32 threads;
  - std/posix sockets, `sendfile(2)` via `importc`;
  - SQLite with the amalgamation compiled in (`nsql.nim`).
- One trap: a GC'd global string read from a thread is rejected
  ("not GC-safe"). That is correct behaviour, and needs a
  `{.cast(gcsafe).}` block or a non-GC global.
- **chronos 4.2.2** (Status' async framework, which has a streaming body
  reader and sendfile) needed **one line**: `sendfile.nim` tests
  `defined(dragonflybsd)`, which never matches. The fix is
  `defined(dragonfly)` (`tools/langstudy/chronos/*.patch`). After that,
  its HTTP server streamed a 3 MB PUT on the Pi. It was not benchmarked.
- **What the std HTTP servers can't do:** `std/asynchttpserver` reads the
  whole body into a string (`maxBody` 8 MB), and so does Mummy (1 MB
  default). Neither can stream an upload. With tus chunks of a few MB
  that is workable, but for streaming you need chronos or your own loop
  like `nimsrv.nim`.

### 5.2 Debugging and profiling

There is no gdb or lldb on the Pi, and no native cc. Nim's tracebacks
(`--stackTrace:on --lineTrace:on`, the debug-build default) are the main
tool. The generated C is
readable, so an ad-hoc printf works. The live libkvm and DDB recipes from
the kernel work don't help with user code. Go has the best story here:
`runtime/pprof` and `net/http/pprof` are pure Go and should work, but this
was not tried on the Pi. LuaJIT has `jit.p` / `jit.dump` and nginx's error
log.

### 5.3 Nim for the frontend (measured on the host)

| Output | Size (raw / gzip -9) |
|---|---|
| `nim js -d:danger`, std/dom + jsfetch file list with std/json (`fe/filelist.nim`) | 92.8 KB / 15.3 KB |
| The same with `JSON.parse` via `importjs` instead of std/json | 16.3 KB / 3.8 KB |
| Karax 1.5.0 hello list with a click handler (`fe/kx.nim`) | 169.6 KB / 24.5 KB |
| Nim → wasm32 freestanding: a `fmtSize` export, ARC (`fe/wasm/`) | 7.9 KB, runs in node |

- **The JS backend works,** but Nim `string` is not a JS string. Records
  coming from `JSON.parse` must use `cstring` fields, so the typed record
  shared with the server isn't the same type on both sides. Karax is a
  maintained virtual-DOM library (v1.5.0, July 2026) with a small user
  base. There is no component ecosystem: no virtual scrolling list, no
  upload widget, no video player.
- **Nim → WASM without Emscripten** works with
  `--os:standalone --cpu:wasm32 --mm:arc --noMain --compileOnly`, then
  `clang --target=wasm32 -nostdlib` with stub `string.h`/`stdio.h`/
  `stdlib.h` and a 20-line `libmini.c` (memcpy, memset, fwrite stub…).
  That is the same model as the Clay UI's `ui/build.sh` (`-nostdlib`,
  `wasm-ld` from `tools/lld`). So Nim code *can* be compiled into
  `clay.wasm` next to `main.c` and called from it. A real libc would come
  from wasi-libc or Emscripten, neither of which is installed.
- **What a Nim backend and Nim frontend would honestly share:** API record
  types (with the `cstring` caveat), validation helpers, and maybe
  path/size formatting. That is perhaps a few hundred lines. The UI work
  (DOM, scrolling lists, file inputs, video, history routing) is browser
  API code in any language, and plain JS is the shortest route for it.

## 6. Non-performance factors

### 6.1 Libraries

| Need | Go | LuaJIT / OpenResty | Nim |
|---|---|---|---|
| SQLite | No cgo, so: ncruces/go-sqlite3 v0.38 (wasm2go translation) **builds only with a patched x/sys** and runs 5× slower than C (below); modernc **does not build** (no dragonfly/arm64 in modernc/libc) | libsqlite3.so via the FFI, already used by FlyNAS (`util/db.lua`) | Amalgamation compiled in, or db_connector |
| BLAKE3 | Pure Go, ⅓ speed | C+NEON via the FFI | C+NEON compiled in |
| tus server | tusd (the reference implementation) | lua-tus-server (mmatuska, OpenResty, tus 1.0 with extensions; not tried) | none found |
| WebDAV | golang.org/x/net/webdav | nginx `http_dav_module` (not compiled in our build) + nginx-dav-ext for PROPFIND, or write it | none found (only a client) |
| Zip streaming | archive/zip (stdlib) | write the zip framing in Lua + zlib/miniz via the FFI (stored/deflate) | zippy package (zip/deflate; streaming not checked) or miniz via C |
| Thumbnails | image/jpeg + x/image/draw, pure Go, slow; no libvips without cgo | libjpeg-turbo/libpng/stb via the FFI (must be cross-built) | same C libraries, compiled in |
| OIDC / sessions | coreos/go-oidc, x/oauth2 | FlyNAS **is** the OIDC provider and session store already | none mature; verify JWTs with BearSSL/LibreSSL by hand |

SQLite micro-benchmark (measured, Pi, tmpfs, WAL, synchronous=normal;
20 000 inserts in one transaction, then 20 000 prepared point selects by
rowid):

| | Insert | Select |
|---|---|---|
| C (from Nim, amalgamation 3.46.1) | 70 ms | 140–143 ms |
| LuaJIT FFI → libsqlite3.so | 70–72 ms | 150–153 ms |
| Go ncruces, prepared statements | 368–378 ms | 719–725 ms |
| Go ncruces, unprepared `db.Exec`/`QueryRow` | 898–928 ms | 1397–1510 ms |

Go's SQLite still manages about 28k selects/s, which is enough for 50
users. But every metadata request costs about 5× the CPU.

### 6.2 Integration with FlyNAS sign-on

- **Sessions:** `flynas_session` cookie → the `sessions` table in
  `flynas.db` (`auth.lua`, `schema.sql`). FlyNAS is also an OIDC provider
  (`/oidc/authorize`, `/oidc/token`, `oidc_key.pem`).
- **LuaJIT:** the file API is one more router entry. It calls the same
  `auth` check and needs no new trust boundary.
- **Go or Nim:** two options. (a) nginx `auth_request` to a Lua location
  (the module is compiled in), forwarding the user ID in a header. That
  costs a subrequest per API call plus the proxy hop of §4.2. (b) Read the
  `sessions` table directly from the other process. That works over SQLite
  WAL, but duplicates the expiry/state logic in a second language. TLS
  stays in nginx either way, unless the server does its own: Go's
  crypto/tls, or Nim with BearSSL/LibreSSL. The A72 has no AES
  instructions, so ChaCha20-Poly1305 would matter there.

### 6.3 Maintenance

- **Go:** we would own the port: about 600 hand-written lines of runtime
  asm/glue plus copied z-files, rebased on each Go release. We would also
  own a patched x/sys for every third-party module that imports it
  (shown here: five files copied amd64→arm64 plus one build tag on
  `asm_bsd_arm64.s`, then `go mod edit -replace`). cgo would be a further
  port. Go's tooling is the best of the three, and its maintainer pool is
  the largest.
- **Nim:** nothing to own in the compiler. Small upstream fixes are likely
  in third-party packages (one so far, in chronos). The language is
  stable at 2.2. The community is small, so new maintainers would have to
  learn it. Reads like typed Python, as the user says; typed records help
  a 10k-line server.
- **LuaJIT:** already in the runtime and patched (MAP_TRYFIXED). FlyNAS is
  written in it, so there is one language and one deploy path
  (`bin/deploy`). Dynamic typing is the main cost as the server grows.
  Mitigate with module discipline, `bin/check` linting and tests. The pool
  of OpenResty experts is moderate; the pool of Lua readers is large.
  OpenResty's LuaJIT fork is actively maintained.

### 6.4 Readability

All three spikes are short:

- Go: 94 lines, the clearest error handling.
- Nim: 146 lines, but it hand-rolls HTTP parsing; with chronos it would be
  about 60.
- Lua: 51 lines, because nginx does HTTP, Range and sendfile.

## 7. Pros, cons, effort and risks

| | Go | LuaJIT / OpenResty | Nim |
|---|---|---|---|
| Upload CPU (ms/MB, measured) | 15–17 | 11–12 | 9–11 |
| Download CPU | 1.6 | 1.0 (nginx) | 0.3–0.5 |
| Extra hop behind nginx | yes (+≈9 ms/MB system) | none | yes |
| Toolchain cost | private port + x/sys + no cgo | none (in place) | none (1-line chronos fix) |
| C libraries | no (no cgo) | yes, FFI, ~15 ns per call | yes, compiled in |
| Libraries for tus, WebDAV, zip, OIDC | best | some (lua-tus-server, nginx dav) | weakest |
| Concurrency and disk stalls | goroutines isolate them | **blocking writes stall a worker** | threads isolate them |
| Typing | static | dynamic | static |
| Shares a frontend | no | no | a little (types only, §5.3) |
| Maintainer pool | large | medium | small |

**Effort (estimated) for a first useful server** (upload/download, folder
tree, changes feed, tus, zip, thumbnails, sharing):

- LuaJIT: about 4–6 weeks. It reuses auth, the DB layer and nginx. tus
  can follow lua-tus-server; the zip framing and the thumbnail FFI are
  written by hand.
- Go: about 4–5 weeks of application code (tusd and webdav off the
  shelf), plus the auth bridge, plus ongoing toolchain upkeep.
- Nim: about 6–8 weeks, because tus, WebDAV framing and OIDC/JWT
  verification are written by hand, plus the auth bridge.

**Risks:**

- **LuaJIT:**
  - Blocking file I/O in workers. Mitigations: tus chunking,
    `ngx.run_worker_thread` (not measured), or the Nim data path.
  - A large dynamically typed codebase.
  - The stdio trap from §4.1.
- **Go:**
  - Port rot on every Go release.
  - Every module that touches x/sys needs the patched copy.
  - Slow SQLite and hashing without cgo.
- **Nim:**
  - The bus factor of the ecosystem.
  - Writing protocol code (tus, WebDAV) yourself.
  - The proxy hop.
  - Thin debugging on the Pi.

## 8. Reproducing

Sources are in `tools/langstudy/` (no binaries). BLAKE3 1.5.4 C sources
come from the upstream release; pass `-d:blake3Dir=` to Nim.

| What | How |
|---|---|
| Nim cross-build | `nim c -d:release -d:blake3Dir=$B3/c -o:nimsrv nimsrv.nim` (picks up `nim.cfg`) |
| libblake3 | `cc -O3 -fPIC -DBLAKE3_USE_NEON=1 -DBLAKE3_NO_{SSE2,SSE41,AVX2,AVX512} -c blake3{,_dispatch,_portable,_neon}.c`, then `cc -shared` → `libblake3.so` (for LuaJIT) or `ar` → `.a` |
| Go | `GOOS=dragonfly GOARCH=arm64 CGO_ENABLED=0 go build` with the patched go1.27.4 (`tools/goport/build.sh`); `gosqlite/` also needs the patched x/sys (see its go.mod) |
| OpenResty | `nginx -p /root/ls/ngx -c conf/nginx.conf` with `ngx/` copied to the Pi; `LSDIR=` picks the upload directory |
| Load | `gcc -O2 -D_GNU_SOURCE lsload.c -lpthread` on the host; `bench.sh LABEL COMM[,COMM] PORT put\|get 8 30 SIZE` (take the Pi lock first); `LSBASE=/p/` for the proxy path |
| Hashing | `b3chunk.c` (C), `b3nim.nim`, `b3ffi.lua` |
| SQLite | `nsql.nim`, `sqlbench.lua`, `gosqlite/` |
| Frontend | `fe/filelist.nim`, `fe/kx.nim` (`--path:` to a karax checkout), `fe/wasm/` (Nim `--os:standalone --cpu:wasm32 --mm:arc --noMain --compileOnly`, then `clang --target=wasm32 -nostdlib -Ife/wasm/inc`) |

## 9. Not verified

- `ngx.run_worker_thread` and `aio threads` for upload writes (the
  proposed mitigation) were not measured. Neither was how much a HAMMER2
  stall hurts other requests on the same worker.
  Since measured: `docs/drive.md` (thread pool recommended; TLS
  measured there too).
- The chronos server was checked for function only (one streamed PUT), not
  benchmarked. Mummy was not run on the Pi.
- Go's pprof and Delve were not tried on dragonfly/arm64. Neither were
  lua-tus-server, a WebDAV path, zip streaming or thumbnails in any
  language. The library rows in §6.1 come from documentation and package
  indexes.
- TLS was not in any measured path. Nor was HTTP/2 to the browser.
- The array upload rates are noisy (45–72 MB/s), and the seafpi VM ran
  throughout. Treat array MB/s as indicative and per-MB CPU as the
  comparison.
- The effort estimates in §7 are judgement, not measurement.
