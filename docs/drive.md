# Drive data path: tus upload, download, and blocking file I/O

Status 2026-11-27. First prototype of the upload/download path of the
on-prem "Google Drive" facsimile, inside the FlyNAS OpenResty as chosen in
`docs/fileserver-language.md`. This doc covers the design, the
measurements on the Pi, and the answer to that study's main open risk:
blocking file I/O in nginx workers.

## 1. Design

Code: `overlay/usr/local/flynas/lua/drive/` (`api.lua` routes, `fsio.lua`
blocking file work, `store.lua` SQLite, `config.lua`), the two locations in
`conf/nginx.conf`, vendored BLAKE3 1.5.4 C in `src/blake3/` (built into
`/usr/local/lib/libblake3.so`: by `bin/deploy` on h2dev, by
`ONLY=blake3 bin/arm-flynas-runtime` for the Pi). Tests and load tools:
`tools/drive/`.

### 1.1 Endpoints (all behind the FlyNAS session cookie, `auth.require_session`)

| | |
|---|---|
| `OPTIONS /drive/api/tus` | tus discovery (no auth): `Tus-Version 1.0.0`, `Tus-Extension creation,termination`, `Tus-Max-Size` |
| `POST /drive/api/tus` | creation: `Upload-Length` (no deferred length), `Upload-Metadata` `filename`, optional `parent`, optional `blake3` → `201 Location: /drive/api/tus/<32 hex>` |
| `HEAD /drive/api/tus/<id>` | `Upload-Offset`, `Upload-Length` |
| `PATCH /drive/api/tus/<id>` | `Content-Type: application/offset+octet-stream`, `Upload-Offset`, `Content-Length` required; 409 on an offset mismatch or a concurrent PATCH; the PATCH that reaches `Upload-Length` also stores the file and answers with `Drive-File-Id` and `Drive-Blake3` |
| `DELETE /drive/api/tus/<id>` | termination |
| `GET /drive/api/files[?parent=N]`, `GET/DELETE /drive/api/files/<id>` | list, metadata, delete (JSON) |
| `GET /drive/api/files/<id>/content` | download: Lua checks the session and owner, then `ngx.exec` to the internal `/_drive_blob/<absolute path>`; nginx's static module serves it with Range, `Content-Disposition` (RFC 5987 name) and `Drive-Blake3` |

Uploads from other users are invisible (404); admins see every file.

### 1.2 Upload path

- The PATCH body is read from `ngx.req.socket()` in pieces (`piece`, 1 MB
  by default), never buffered whole. Each piece is hashed (BLAKE3 C+NEON
  through the FFI) and written with `write(2)` through the FFI (never
  `io.*`, see the stdio trap in fileserver-language.md §4.1).
- **Hasher state is persisted between PATCHes, not recomputed at the end.**
  `blake3_hasher` is a 1.9 KB struct without pointers, so its bytes are the
  state. After each PATCH it goes into `tmp/<id>.st` (magic, offset,
  hasher; tmp + rename). Hashing at finalize would read the whole file back
  from the array: a second full pass at array speed, at the moment the
  client is waiting for the final 204. The state file is also what lets any
  worker, or any pool thread, continue an upload.
- The state file, not the data file, is the authority for the offset. A
  broken connection keeps what arrived (the partial `receive` result is
  written and the state saved), as tus asks. After a crash the two can
  disagree because neither is fsynced per PATCH: data longer than the
  state is cut back; data shorter (state reached the disk, data didn't) is
  rehashed from byte 0, the only time an upload is read back.
- **Finalize:** `fsync` the data file, compute the digest, rename into the
  content-addressed store `blobs/ab/abcdef…` (BLAKE3 hex), `fsync` the
  directory, then insert the `files` row and delete the `uploads` row in
  one transaction. An identical blob already present means the new copy is
  dropped (dedup on the *server-computed* hash only).
- **Client pre-processing (design note from the user):** future clients
  should do as much work as possible before upload (hashing, thumbnails,
  text extraction, chunking) to spare the Pi. Creation already accepts a
  client-computed `blake3` in `Upload-Metadata`; for now finalize compares
  it with the server hash and rejects a mismatch with **460** (the tus
  checksum extension's status) before the blob reaches the store. A later
  version can skip server hashing for clients it trusts, but must never
  dedup across users on a client-claimed hash alone: a client that claims
  someone else's hash would otherwise be handed that file.
- **Schema** (`drive.db` in the drive root, so metadata moves with the
  blobs): `files(id, parent_id, name, size, blake3, mtime, owner_id)` and
  `uploads(id, user_id, parent_id, name, length, created, blake3)`.
  `parent_id` is stored but there is no folder API yet.
- `util/db.lua` now reads INTEGER columns with `sqlite3_column_int64` and
  binds integers past 2^31 with `bind_int64`; it used to truncate file
  sizes over 2 GB.

### 1.3 Where blocking work runs

Every function in `fsio.lua` and `store.lua` takes and returns only plain
values, so `api.lua`'s `call()` can run it either inline (`io = inline`)
or in the nginx thread pool `drive` through `ngx.run_worker_thread`
(`io = thread`, ngx_lua 0.10.26 has it). In thread mode the worker only
does network I/O, TLS and the session check; open, write, hash, fsync,
rename and every `drive.db` statement (a WAL commit on the array can wait
as long as a data write) run in pool threads. The hasher state crosses the
VM boundary as a 1.9 KB string per piece.

Config: optional `/usr/local/flynas/conf/drive.conf` (`root`, `io`,
`piece`, `max_size`; read per worker, so `service flynas reload` applies
it), and `conf/drive-threads.conf` with `thread_pool drive threads=4;`.
The pool lives in an optional glob include because h2dev's pkg openresty
is built without `--with-threads` and rejects `thread_pool`; there Drive
falls back to inline. The Pi's runtime has threads.

### 1.4 nginx thread pools crashed on DragonFly (fixed in our nginx build)

The first thread-mode request on the Pi killed the worker: SIGSEGV in
`ngx_kqueue_process_events` (`far 0x18`). nginx wakes the event loop from a
pool thread with an `EVFILT_USER` kevent. It registers that event with
`udata = 0` and sets `udata` only on the later `NOTE_TRIGGER` kevent.
FreeBSD and macOS update `udata` when a knote is modified; DragonFly's
`kqueue_register()` does not for `EVFILT_USER` (`kern_event.c`: the
`user_filtops` branches call `filt_usertouch()` and skip the `udata`
copy that every other filter gets). The completion came back with a NULL
event pointer. This breaks **every** nginx thread-pool user on DragonFly,
x86 included: `ngx.run_worker_thread`, `aio threads`, and thread-pool
sendfile. `bin/arm-flynas-runtime` now patches
`ngx_kqueue_notify_init()` to pass `udata` at `EV_ADD`. The kernel-side fix
(copy `udata` in the `user_filtops` branches too, as FreeBSD does) is not
made yet.

## 2. Measurements (Pi 4, 1.2 GHz, 32 GB hammer2 RAID6 on 16 GB slices of 4 USB SSDs)

Setup: FlyNAS on the Pi (kernel #15, nginx with the kqueue fix, 4 workers
unless noted), seafpi VM running beside it (its qemu used 20-90% of a CPU
during the runs, which adds noise). Load from the host over GbE:
`tools/drive/bench.sh` → `tus.py load` with 8 tus clients uploading 64 MB
files in 8 MB PATCHes for 60 s (stats from the last 45 s), random data so
nothing dedups. Probes: 4 keep-alive connections each fetching a cheap
authenticated admin GET (`/api/session`), the static UI (`/`, 117 KB) and
`/api/health` every 100 ms. CPU from `lsprof.sh` on the Pi. One run per
row, so differences under ~15% are noise. Latencies in ms.

| run | upload MB/s | nginx CPU (ms per MB) | session p50/p99 | `/` p50/p99 | health p50/p99 | worst probe |
|---|---|---|---|---|---|---|
| idle, no load | | | 27 / 255 | 14 / 286 | 8.7 / 142 | 648 |
| (a) inline, TLS 1.3 AES-256-GCM | 27.0 | 206% (76) | 131 / 668 | 196 / 1310 | 113 / 606 | 2051 |
| (a) inline, ChaCha20 | 35.1 | 160% (46) | 85 / 506 | 50 / 1701 | 55 / 466 | 5724 |
| (b) thread, ChaCha20 | 36.3 | 177% (49) | 106 / 464 | 415 / 1293 | 115 / 469 | 1485 |
| (a) inline, plain http | 49.9 | 114% (23) | | 830 / 5996 | 118 / 1174 | 6959 |
| (b) thread, plain http | 47.0 | 143% (30) | | 101 / 884 | 47 / 415 | 1298 |
| (a) inline, ChaCha, **array busy** | 13.9 | 72% (52) | 206 / 1266 | 234 / 2364 | 141 / 1368 | 5817 |
| (b) thread, ChaCha, **array busy** | 19.7 | 107% (54) | 102 / 671 | 99 / 1524 | 82 / 648 | 2025 |
| (a) inline, ChaCha, 1 MB PATCHes | 29.4 | 146% (50) | 192 / 1169 | 975 / 3096 | 189 / 1163 | 4131 |
| (b) thread, ChaCha, 1 MB PATCHes | 25.1 | 154% (61) | 39 / 261 | 40 / 567 | 48 / 264 | 991 |
| (a) inline, ChaCha, 8 workers | 43.0 | 186% (43) | 51 / 598 | 19 / 1653 | 21 / 582 | 2286 |
| (b) thread, ChaCha, 8 workers | 37.8 | 194% (51) | 58 / 598 | 30 / 1226 | 53 / 577 | 1786 |
| (b) thread, ChaCha, 2 workers | 27.3 | 111% (41) | 266 / 821 | 1357 / 2499 | 263 / 843 | 2499 |

"Array busy" = a concurrent `dd if=/dev/urandom bs=1m count=3000` into
`/data/r6pi` (it wrote 20-24 MB/s alongside the upload). "Plain http" used
a temporary port-80 copy of the Drive location (not committed) to price
TLS. The plain-http runs had no `/api/session` probe (not routed on 80).

What the numbers say:

1. **TLS dominates the CPU.** The A72 has no AES instructions: AES-256-GCM
   (Python's default TLS 1.3 suite) costs 76 ms of nginx CPU per MB,
   ChaCha20 46, plain http 23. The Pi is CPU-bound at 27-50 MB/s, not
   array-bound. Follow-up done 2026-11-27 (§5.1): server order with the
   ChaCha20 suites first, so clients that offer AES-GCM first still get
   ChaCha20.
2. **(b) removes the multi-second stalls; (a) does not.** Whenever the
   disk side gets slow (array busy, plain http where the disk becomes the
   bottleneck, short PATCHes where a finish/fsync/SQLite commit comes every
   1 MB), inline mode puts probes behind blocked workers: worst cases of
   4-7 s and p99s of 1.2-6 s. Thread mode keeps the worst case at 1-2 s
   and halves p50 and p99 in those runs, and uploads faster on the busy
   array (19.7 vs 13.9 MB/s), since a worker stuck in `write()` also stops
   receiving on its other sockets.
3. **When TLS saturates the CPU, the two modes are close.** With 8 MB
   PATCHes over ChaCha20 and the array idle, all four cores are busy with
   crypto, and probe latency is CPU queueing in both modes. Thread mode
   costs about 3-7 ms more CPU per MB (1 MB pieces and the 1.9 KB hasher
   state cross the Lua VM boundary).
4. **Workers:** 8 workers (2 per core) help inline mode most, because a
   probe is less likely to land on a blocked worker, but they don't remove
   its tail (max 2.3 s). 2 workers are worse in every column. Keep `auto`
   (4).
5. Even idle, `/api/session` takes 27 ms p50 and up to 255 ms p99 while
   `/api/health` takes 0.65 ms single-threaded. Cause measured and fixed
   2026-11-27 (§5.2): the per-request open/close of `flynas.db`.

## 3. Recommendation: (b), `ngx.run_worker_thread`, as the default

Run Drive's file and SQLite work in the `drive` thread pool (`io = thread`,
4 threads, `worker_processes auto`). That is what the Pi runs now. The
deciding number is the tail under a slow array: p99 for the admin GET of
671 ms vs 1266 ms and a worst case of 2.0 s vs 5.8 s, at 40% more upload
throughput. When TLS saturates the CPU, (b) costs ~10% more CPU per MB
and buys nothing, which is a fair price for not stalling the UI whenever
a disk gets slow. Inline stays available (`io = inline`) and is the
automatic fallback when nginx lacks threads (h2dev's pkg build).

`aio threads` for downloads was not measured. Downloads over HTTPS can't
use `sendfile` (nginx encrypts in userspace), so a blob read blocks the
worker the same way. `conf/drive-aio*.conf` is the hook: a file with
`aio threads=drive;` turns it on once nginx has the kqueue fix.

## 4. Known gaps

- Delete vs finalize race: deleting the last file row of a blob unlinks
  it, while a concurrent upload of the same content can find the blob
  present, drop its own copy, and then commit a row pointing at the
  unlinked blob. Needs a lock or a "pending" refcount.
- No folder API (`parent_id` is stored only); no quota; no rename/move.
- PATCH needs `Content-Length` (no chunked request bodies), and the tus
  `creation-defer-length`, `concatenation`, `checksum` and `expiration`
  extensions are absent. Abandoned uploads are never expired.
- h2dev can't test thread mode (pkg nginx has no `--with-threads`).
  (`install.sh` and `bin/deploy` now write `drive-threads.conf` and a
  default `drive.conf` to match the build, §5.3.)
- The kernel `EVFILT_USER` fix (§1.4) is not made.

## 5. Follow-up 2026-11-27: TLS suite order, API latency, install parity

### 5.1 ChaCha20 in server order

`conf/nginx.conf`: `ssl_prefer_server_ciphers on` and one `ssl_ciphers`
list, TLS 1.3 names first (`TLS_CHACHA20_POLY1305_SHA256`, then the two
AES-GCM suites), then ECDHE-ECDSA/RSA CHACHA20-POLY1305, then the AES-GCM
suites. The two nginx builds need different mechanisms for TLS 1.3:

- **Pi: LibreSSL 3.6.1** (the base system's private libssl; `nginx -V`
  says "built with LibreSSL"). LibreSSL has no `SSL_CONF` API, so nginx
  refuses `ssl_conf_command`. It does accept TLS 1.3 suite names in the
  cipher string (`ssl_ciph.c`: a named 1.3 suite replaces the default 1.3
  list), and its TLS 1.3 server picks with `ssl3_choose_cipher()`, which
  honours `SSL_OP_CIPHER_SERVER_PREFERENCE` for 1.3 as for 1.2.
- **h2dev: OpenSSL 3.0** (pkg openresty). OpenSSL skips the 1.3 names in
  the cipher string and takes its 1.3 order from `ssl_conf_command
  Ciphersuites ...`, written to `conf/tls-openssl.conf` only for OpenSSL
  builds (optional glob include). Server preference also covers 1.3.

Not `PrioritizeChaCha`: it picks ChaCha only when the client lists it
first (phones without AES hardware), so PCs and phones with AES
instructions would still get AES-GCM, which is what costs the Pi. The
goal is ChaCha whenever the client offers it at all.

Verified with `openssl s_client` from the host, on both: default
handshake → `TLS_CHACHA20_POLY1305_SHA256` (1.3) and
`ECDHE-ECDSA-CHACHA20-POLY1305` (1.2); a client listing AES-256-GCM first
still gets ChaCha20 on both versions; a client without ChaCha gets
`TLS_AES_128_GCM_SHA256` / `ECDHE-ECDSA-AES128-GCM-SHA256`.

Pi, `tools/drive/bench.sh`, 8 clients × 64 MB files in 8 MB PATCHes,
thread mode, Python's default client (offers AES-256-GCM first). One run
each; seafpi's qemu used 45-103% of a CPU alongside, so ±15%.

| run | suite | upload MB/s | nginx CPU | ms CPU per MB |
|---|---|---|---|---|
| before (old conf, old db.lua) | AES-256-GCM | 20.7 | 180% | 87 (qemu at 103%) |
| before (old conf, new db.lua) | AES-256-GCM | 28.7 | 211% | 74 |
| after (new conf, old db.lua) | ChaCha20 | 34.0 | 181% | 53 |
| after (new conf, new db.lua) | ChaCha20 | 35.1 | 161% | 46 |

### 5.2 Why cheap admin requests took 27 ms

Measured, not assumed. A LuaJIT script on the Pi (as `www`, through the
real `util/db.lua`) timed each phase of the `require_session` pattern
(open, the session JOIN, close), 50 iterations:

| | open | query | close | total |
|---|---|---|---|---|
| no other connection open (how FlyNAS ran) | 8.1 p50 / 53 p90 | 0.19 | 3.3 / 37 | 11.7 / 79 ms |
| one other connection held open | 1.2 | 0.13 | 0.19 | 1.5 ms |
| query on a kept connection | | 0.09 | | |

No worker kept a connection, so every request was the last one to close
`flynas.db`: SQLite checkpoints and deletes `-wal` and `-shm`, and the
next open creates them again, each a synchronous UFS metadata update on
the SD card. Not the cause: the query itself (0.1-0.2 ms), PRAGMAs, any
per-request write (`require_session` only reads; there is no session
touch), TOTP or crypto (not on this path). `/api/session` paid it twice:
the router's `require_session` and again in `auth_api.session`.

A commit costs 2.5 ms p50 with `synchronous = FULL` on the SD card and
0.07 ms with `NORMAL`. Cheap GETs don't commit, so this is not on the
27 ms path; FlyNAS keeps the default `FULL` because the writes are
security state (sessions, users, TOTP, OIDC grants) that must not come
back after a power cut. No prepared-statement cache either: a whole
query on a kept connection is 0.09 ms.

**Fix** (`util/db.lua`): `db.open()` returns one shared connection per
worker for databases under `/usr/local/flynas/` and `close()` keeps it,
so none of the ~60 call sites changed. Rules, in the code's comment:
not in `init_by_lua` (the master; a SQLite connection must not cross
`fork()`), not for data-volume databases (Drive's `drive.db`: an fd held
for the worker's life would make that volume's `umount` fail), not in
thread-pool VMs. Sharing between the requests and timers of one worker
is safe because `query()`/`exec()` never yield, so statements can't
interleave and no read snapshot outlives a statement; `close()` rolls
back an explicit transaction left open. Multiple workers on one WAL file
is what WAL and `busy_timeout` are for; the setuid helper doesn't touch
the DB, and `cron/hourly-snapshots.sh` uses the sqlite3 CLI as before
(it now finds `-wal`/`-shm` already there, owned by `www`).
`auth_api.session` reuses the router's `ngx.ctx.user`.

Latency from the host, sequential keep-alive GETs (300 each, ms):

| | Pi before p50/p90/p99 | Pi after | h2dev before | h2dev after |
|---|---|---|---|---|
| `/api/session` | 25.9 / 104 / 163 | 1.74 / 2.5 / 2.8 | 12.5 / 15.3 / 19.4 | 4.45 / 4.8 / 5.7 |
| `/api/users` | 26.1 / 29 / 159 | 2.02 / 2.6 / 3.5 | 12.2 / 13.5 / 21.3 | 4.56 / 4.9 / 5.8 |
| `/api/setup/status` | 13.8 / 20 / 82 | 1.78 / 2.3 / 3.5 | 8.3 / 9.2 / 12.3 | 4.17 / 4.5 / 5.0 |
| `/api/health` | 1.6 / 2.1 / 2.5 | 0.88 / 1.1 / 1.4 | 4.0 / 4.5 / 5.4 | 3.9 / 4.3 / 4.8 |
| `/` (117 KB) | 4.6 / 5.2 / 6.0 | 4.05 / 4.6 / 6.1 | 14.1 / 15.6 / 18.2 | 14.6 / 16.2 / 18.4 |

h2dev goes through an ssh tunnel (~3.9 ms floor, see `/api/health`).
Under the 8-client upload (the bench runs above), the `/api/session`
probe went from 94 p50 / 472 p99 ms (new TLS, old db.lua) to 4.3 / 77.

### 5.3 Install parity

`scripts/nginx-features.sh` (run by `install.sh` and `bin/deploy`) reads
`nginx -V` and writes the build-dependent includes: `drive-threads.conf`
only with `--with-threads`, `tls-openssl.conf` only for OpenSSL, and a
default `drive.conf` (`root = /var/db/flynas-drive`, `io` = thread or
inline to match) only when none exists, so the Pi's `root =
/data/r6pi/drive` stays. `install.sh` also builds `libblake3.so` on
x86_64 (the Pi's runtime tarball ships it). Run on h2dev (threads=no,
tls=openssl) and the Pi (threads=yes, tls=libressl); a fresh install
(`bin/fresh-install`) was not run.
