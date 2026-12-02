# Drive data path: tus upload, download, and blocking file I/O

Status 2026-11-27. First prototype of the upload/download path of the
on-prem "Google Drive" facsimile, inside the FlyNAS OpenResty as chosen in
`docs/fileserver-language.md`. This doc covers the design, the
measurements on the Pi, and the answer to that study's main open risk:
blocking file I/O in nginx workers.

**Decision (2026-12-01):** the file server is built inside FlyNAS's
existing OpenResty, in LuaJIT. The hot loops (BLAKE3 hashing, file writes)
are C called through the FFI. There is no separate server process and no
proxy hop. The code follows the zero-build layout in §7: nginx config,
application modules and LuaCATS type definitions are kept apart,
OpenResty loads the `.lua` files directly, and lua-language-server checks
types in CI.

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
tls=openssl) and the Pi (threads=yes, tls=libressl; tls=openssl since the
OpenSSL 3.5 runtime, §6); a fresh install (`bin/fresh-install`) was not run.

## 6. TLS performance: nginx on a private OpenSSL 3.5 with arm64 asm (2026-11-27)

The base LibreSSL 3.6.1 is built `-DOPENSSL_NO_ASM` on arm64
(`lib/librecrypto/Makefile`; the fork's LibreSSL has no aarch64 asm at all),
so ChaCha20, Poly1305, AES, GHASH, SHA, bignum and P-256 were all plain C.
`bin/arm-flynas-runtime` now builds a private static **OpenSSL 3.5.9** and
links nginx against it. The base system keeps LibreSSL (`/usr/bin/openssl`,
ssh, `jwt.lua`'s `openssl dgst`). `SSL_LIB=libressl` gives the old build.

- **Version:** 3.5 is the current LTS (supported to 2030-04). 3.0 LTS
  ended 2026-09 (3.0.22 was its last release), and 3.6/4.x are not LTS.
- **Configure:** stock `BSD-aarch64` target (perlasm `linux64`, ELF), so no
  custom `.conf` is needed. `no-shared no-tests no-docs no-async no-engine
  no-module no-devcryptoeng no-legacy no-ssl3 no-comp`. `no-async` because
  our libc has no `makecontext`. The asm modules built are chacha-armv8
  (NEON), poly1305-armv8, vpaes-armv8 and bsaes-armv8 (NEON AES), armv8-mont,
  ecp_nistz256-armv8, sha1/sha256/sha512-armv8 and keccak1600. GHASH stays
  C (`gcm_ghash_4bit`): on aarch64 OpenSSL has only the PMULL `ghashv8`
  (its `ghash-neon` is 32-bit ARM only), and the A72 has no PMULL.
- **CPU feature detection** (`crypto/armcap.c`): on an unknown BSD,
  OpenSSL has no `getauxval`/`elf_aux_info` path and falls back to SIGILL
  probes. Those work on our kernel (EL0 undefined instructions raise
  SIGILL), but with `machdep.trap_verbose=1` every probe that faults prints
  a console line, 11 per process start. The build patches armcap.c: on
  DragonFly arm64, `OPENSSL_armcap_P = ARMV7_NEON` (NEON is architectural
  in the arm64 ABI), with no probing. So AES/PMULL/SHA are never "detected"
  on the Pi. `openssl3 info -cpusettings` prints `OPENSSL_armcap=0x1`. The
  env override still comes first: on a CPU with the crypto extensions, set
  `OPENSSL_armcap=0x3d` (NEON|AES|SHA1|SHA256|PMULL) in nginx's
  environment, or better, give the kernel `AT_HWCAP` plus `elf_aux_info()`
  (docs/go-dragonfly-arm64.md §2.10). The RSA "neonized" Montgomery path
  needs the MIDR (`ARMV8_CPUID`) and stays off. FlyNAS's cert is ECDSA
  P-256, so it doesn't matter.
- **Correctness:** a 3 MB known-answer comparison against the host's
  OpenSSL 3.0 (ChaCha20, AES-128/256-CTR, AES-CBC enc/dec, SHA-1/256/512,
  SHA3-256, MD5, Poly1305, GMAC, HMAC) matched byte for byte on the Pi.
  test-drive.sh pi passed 22/22 and `tools/uitest/test-pi.mjs` passed.
- **nginx/Lua:** `nginx -V` says "built with OpenSSL 3.5.9", so
  `scripts/nginx-features.sh` now writes `tls-openssl.conf` on the Pi too.
  ngx_lua links with `-Wl,-E`, so the libcrypto symbols that are linked in
  are exported. `resty.sha256`, `resty.random`, `resty.aes` (FFI) and
  `ngx.hmac_sha1` (TOTP) were checked on a scratch nginx on the Pi.
- **Size:** nginx (stripped) grew from 1.21 MB to 6.70 MB. The static
  `openssl` 3.5 binary ships as `/usr/local/bin/openssl3` (6.07 MB) for
  `speed` and `s_client`. The runtime tarball grew from 4.9 MB to 10.4 MB.
- **Cipher order** (same `nginx.conf`, plus `tls-openssl.conf`), checked
  from the host with `openssl s_client`:
  - the default client gets `TLS_CHACHA20_POLY1305_SHA256`;
  - a client listing AES-256-GCM, then AES-128-GCM, then ChaCha20 still gets ChaCha20;
  - an AES-only TLS 1.3 client gets `TLS_AES_128_GCM_SHA256`;
  - with TLS 1.2: `ECDHE-ECDSA-CHACHA20-POLY1305`, also when AES is listed first, and
    `ECDHE-ECDSA-AES128-GCM-SHA256` without ChaCha;
  - Python's default context gets ChaCha20.

### 6.1 Measurements (Pi 4, 1.2 GHz, kernel #17, seafpi running)

`openssl speed`, LibreSSL 3.6.1 `/usr/bin/openssl` against OpenSSL 3.5.9
`openssl3`, in MB/s (8 KB blocks) or operations/s. seafpi's qemu used about
10-60% of one CPU during the runs.

| | LibreSSL 1 core | OpenSSL 1 core | LibreSSL `-multi 4` | OpenSSL `-multi 4` |
|---|---|---|---|---|
| ChaCha20-Poly1305 (AEAD) | n/a¹ | 213 | n/a¹ | 848 |
| ChaCha20 alone | 134 | 268 | | |
| AES-128-GCM | 39.6 | 46.7 | 156 | 181 |
| ECDSA P-256 sign/s | 242 | 6621 | 979 | 25036 |
| ECDSA P-256 verify/s | 387 | 2297 | 1301 | 7450 |
| ECDH P-256 op/s | 269 | 3036 | 1049 | 9371 |

¹ LibreSSL's `speed` can't select its ChaCha20-Poly1305 (EVP_AEAD only).
Its C ChaCha20 alone is 134 MB/s; with C Poly1305 the AEAD is estimated
(not measured) at roughly 90-100 MB/s. AES-GCM barely moves: vpaes is
only ~1.2x the C tables, and GHASH is C in both.

nginx, same Drive setup as §5.1 (`tools/drive/bench.sh`: 8 tus clients,
64 MB files in 8 MB PATCHes, thread mode; server picks ChaCha20). nginx's
CPU comes from `lsprof.sh` over 45 s. One binary swap between runs, and
seafpi's qemu at 58-95% of a CPU, so ±15%:

| run | upload MB/s | nginx CPU | ms CPU per MB | qemu |
|---|---|---|---|---|
| LibreSSL #1 | 33.1 | 169% | 51.1 | 63% |
| LibreSSL #2 | 36.9 | 191% | 51.7 | 58% |
| OpenSSL #1 | 31.3 | 140% | 44.8 | 95% |
| OpenSSL #2 | 34.6 | 164% | 47.4 | 65% |
| (80214d0, LibreSSL, §5.1) | 35.1 | 161% | 46 | |

Download, 4 parallel `curl` GETs of a 64 MB Drive file (page-cached) for 40 s
(`/drive/api/files/<id>/content`, so no sendfile under TLS). TLS
handshakes are 8 parallel `openssl s_time -new` from the host for 20 s, with
full TLS 1.3 handshakes (X25519 + ECDSA P-256 signature):

| | download MB/s | nginx CPU | ms CPU per MB | handshakes/s |
|---|---|---|---|---|
| LibreSSL | 80.3 | 174% | 21.7 | 420 |
| OpenSSL | 104.0 | 119% | 11.4 | 998 |

What it means:

1. **Downloads and handshakes win big.** Download CPU per MB halves, and
   one Pi now nearly fills GbE (104 MB/s) with CPU to spare. Handshakes
   go up 2.4x. The ECDSA sign is 27x faster, so the X25519 C code and
   the kernel/TCP cost per connection now dominate.
2. **Uploads gain only ~10%** (51 → 45-47 ms/MB), and throughput is
   unchanged (31-37 MB/s, CPU still saturated). This matches the cipher
   arithmetic: ChaCha20-Poly1305 at 213 MB/s is ~4.7 ms per MB, against
   ~10 ms/MB (estimated) for LibreSSL's C. So the AEAD was never most of
   the 46 vs 23 ms/MB HTTPS-over-HTTP gap in §2. The system split moved
   from user 32-38% / sys 53-59% (LibreSSL) to user 28-29% / sys 64%
   (OpenSSL). The remaining upload cost is kernel-side (receive, hammer2
   write, the thread-pool hand-off) plus per-record overhead.
   **Hypothesis, not measured:** without `read_ahead`, OpenSSL and
   LibreSSL `SSL_read` each record with two `recv()` calls (the 5-byte
   header, then the body), about 128 syscalls per MB against a handful
   for plain HTTP's large reads. `SSL_CTX_set_read_ahead()` needs a small
   nginx patch (no directive exists). A ktrace count on the Pi would
   confirm it first.
3. **AES-GCM is still ~4.5x slower than ChaCha20** on the A72, so the
   ChaCha20-first server order (§5.1) stays essential.

### 6.2 Porting the asm into the base LibreSSL? Not worth it

The fork's LibreSSL 3.6.1 wires up only x86_64 perlasm, and every other
architecture builds `-DOPENSSL_NO_ASM`. An arm64 port would mean importing
the chacha/poly1305/vpaes/armv8-mont/nistz256 perlasm plus the dispatch
glue: an armcap equivalent, and asm entry points in `chacha.c`/`poly1305.c`,
which are C-only (chacha-merged, poly1305-donna). Only x86_64 is wired
for P-256 nistz256. That is a sizable fork divergence. The base users
don't need it:
- **OpenSSH:** its default `chacha20-poly1305@openssh.com`, curve25519
  and ed25519 are OpenSSH's own C, not libcrypto, so they would not speed
  up.
- **Other base tools** (fetch, pkg, `jwt.lua`'s CLI calls) are not
  throughput paths.

nginx is the only hot TLS consumer, and it now has its own OpenSSL. If ssh
throughput matters later, the lever is in OpenSSH (a NEON ChaCha20 in its
`chacha.c`), not in libcrypto.

### 6.3 nginx on the AOR libc (2026-11-27, kernel #26)

The Pi's nginx (`/usr/local/nginx/sbin/nginx`) links OpenSSL statically
but libc **dynamically** (`/lib/libc.so.8`), so the arm64-optimized-routines
libc swapped in at Progress 9c (hw-audit.md §11 item 3) already reached
it at the next restart: no relink was needed. To measure it, nginx was run
once against the stock copy (`LD_LIBRARY_PATH` pointing at a directory
holding `libc.so.8.pre-aor` as `libc.so.8`; `/etc/libmap.conf` keyed on the
nginx path made every libc symbol "not found" and was dropped), then
restarted normally.

Same method as §6.1: `tools/drive/bench.sh` upload (8 tus clients, 64 MB
files, 8 MB PATCHes) and 4 parallel GETs of a 64 MB Drive file for 40 s,
nginx CPU from `lsprof.sh`; seafpi's qemu at 58-79% of a CPU.

| run | upload MB/s | nginx CPU | ms/MB | download MB/s | nginx CPU | ms/MB |
|---|---|---|---|---|---|---|
| stock libc #1 | 47.6 | 180% | 37.9 | 104.7 | 127% | 12.1 |
| stock libc #2 | 47.1 | 178% | 37.8 | 108.4 | 120% | 11.0 |
| AOR libc #1 | 47.4 | 166% | 35.0 | 98.3 | 95% | 9.6 |
| AOR libc #2 | 45.8 | 165% | 36.1 | 109.4 | 104% | 9.5 |

The AOR libc saves about 6% of nginx CPU per MB on upload and about 17%
on download (the response path is memcpy-heavy: Lua strings, the
OpenSSL record buffers). Upload throughput is now 46-48 MB/s on #26
against 31-37 MB/s on #17 in §6.1, from the kernel work in hw-audit.md
§11 (busdma, genet), not the libc.

The two static runtime binaries, `flynas-helper` and `flcrypt`, were
relinked against the sysroot's AOR `libc.a` (`ONLY=helper
bin/arm-flynas-runtime`) and deployed; the old copies are in
`/root/libc-nginx-bak-20261127/` on the Pi. Everything else in the
runtime (luajit, sqlite3, dnsmasq, openssl3) is dynamic. After the
change: FlyNAS 200, `tools/drive/test-drive.sh pi` 22/0,
`tools/uitest/test-pi.mjs` all OK, seafpi :20001 302.

## 7. Code layout: zero-build OpenResty, LuaCATS types checked in CI (target, 2026-12-01)

The file server lives in FlyNAS's OpenResty, so its layout is FlyNAS's
layout. The goal is **zero build** for everything except the C hot loops:
the `.lua` files in the repo are the files nginx runs, with no compile,
bundle or transpile step (no Teal, no Fennel, no minifier). Deploying Lua
is copying files and `service flynas reload`. Type safety comes from
LuaCATS annotations (`---@class`, `---@param`, `---@return`), which are
plain Lua comments: OpenResty ignores them, and lua-language-server
(LuaLS) checks them in CI.

### 7.1 Three separate trees

| Tree | Repo path | Installed at | Contains | Loaded by |
|---|---|---|---|---|
| nginx config | `overlay/usr/local/flynas/conf/` | `/usr/local/flynas/conf/` | `nginx.conf` and its includes (`drive-threads.conf`, `tls-*.conf`, …) | nginx |
| Application modules | `overlay/usr/local/flynas/lua/` | `/usr/local/flynas/lua/` | every module (`auth`, `router`, `api.*`, `util.*`, `drive.*`), annotated with LuaCATS | `lua_package_path` (`/usr/local/flynas/lua/?.lua`) |
| Type definitions | `types/` (repo root, outside `overlay/`) | **not installed** | `---@meta` files only: OpenResty/ngx_lua APIs we use, LuaJIT `ffi` cdata types, shared record shapes | LuaLS only, via `.luarc.json` `workspace.library` |

The C hot loops stay in `overlay/usr/local/flynas/src/` (`blake3/`, and
any later ones such as zip or thumbnails). They are the only part with a
build step: `bin/deploy` on h2dev and `ONLY=blake3 bin/arm-flynas-runtime`
for the Pi produce `/usr/local/lib/lib*.so`, which the Lua side loads with
`ffi.load`.

### 7.2 Rules

1. **nginx config holds no logic.** A `*_by_lua_block` is a single line
   that calls a module: `content_by_lua_block { require("drive.api").handle() }`.
   Anything longer goes in a module, so that LuaLS sees and checks it. The
   current `*_by_lua_file` entry points (`init.lua`, `router.lua`,
   `monitor_worker.lua`) are modules on the package path and follow the
   same rule; moving them to `require(...)` one-liners is optional.
2. **Modules are plain files under `lua/`, named by their `require` path**
   (`lua/drive/fsio.lua` is `drive.fsio`). No path tricks, no `package.loaded`
   patching, no code generation. One module returns one table.
3. **Each FFI binding has one owner module** with the `ffi.cdef` and the
   `ffi.load` (today `drive/fsio.lua` owns BLAKE3 and `write(2)`;
   `util/db.lua` owns SQLite). Its cdata types are described once in
   `types/` (e.g. `---@class blake3_hasher: ffi.cdata*`), so that callers
   see typed values rather than `any`.
4. **Thread-pool functions are typed by what they may take.** Functions run
   through `ngx.run_worker_thread` (`drive/fsio.lua`, `drive/store.lua`) take
   and return only strings, numbers, booleans and nil (§1.3). Their
   annotations say so, and they must not touch `ngx.*`.
5. **`types/` is never on `lua_package_path` and never deployed.** It only
   describes; it never runs. A `---@meta` file that is accidentally
   `require`d would return nothing useful, so it must not be reachable.
6. **Third-party APIs are described, not vendored.** For `ngx.*`, `ndk`,
   `cjson` and the `resty.*` libraries we use, the definitions come from a
   pinned copy of a maintained OpenResty LuaCATS definition set if one fits,
   otherwise from our own minimal `types/ngx.lua`, covering only the calls
   we make. Either way they live in `types/`.

### 7.3 Type checking in CI (in place 2026-12-01)

- `.luarc.json` at the repo root:
  - `runtime.version = "LuaJIT"`;
  - `workspace.library = ["types", "tools/luals/defs/openresty/library"]`;
  - `diagnostics.globals` for the nginx-provided globals (`ngx`, `ndk`);
  - `workspace.ignoreDir` keeps it to our Lua (not `tools/`, `ui/`, `attic/`);
  - nil and type-mismatch checks at their default (strict) level.
- `tools/luals/install.sh` installs the pinned LuaLS (3.19.2) and the
  pinned LuaCATS/openresty definitions into `tools/luals/` (gitignored),
  verifying each download's sha256. The OpenResty definitions carry no
  licence file, so they are fetched, not vendored into `types/`. Bumping
  either pin is a commit to that script.
- `bin/check` runs the type check first, from the repo root so the
  relative library paths resolve:
  ```sh
  lua-language-server --check . --configpath="$PWD/.luarc.json" \
      --checklevel=Warning --check_format=json --logpath=...
  ```
  It fails on any warning and prints them as `file:line: [code] message`.
  `bin/check --types` runs only this step and needs no VM; that is the CI
  entry point. `bin/deploy` runs the full `bin/check` before it ships.
- The LuaJIT syntax check on the VM stays as step 2, because it uses the
  exact parser OpenResty runs.
- Adoption is incremental. Unannotated code type-checks mostly as `any`, so
  the whole tree passes today; annotations are added module by module.

### 7.4 Gaps against the target (2026-12-01)

- No CI runner yet. `bin/check --types` is what it will run.
- Annotated so far: `util/db.lua` (`util.db.conn`, `open`, `query`,
  `query_one`), the `open_db()` helpers in `api/*`, `drive/api.lua`'s
  `fail()` and `get_own_upload()`, and `parse_url()` in `util/probe.lua` /
  `util/notify.lua`. The rest of `drive/*` (fsio's thread-pool functions,
  rule 4) still states its contract only in prose.
- `types/ffi.lua` mirrors the cdata the Lua side touches by field
  (`drive_upload_state`, `blake3_hasher`, the sqlite handles), not every
  cdef'd function (rule 3).
- Getting the existing tree to zero warnings (224 at first run) took:
  typing `db.open()` so `conn` isn't `nil|conn` (most of them),
  `assert(io.open(...))` for `/dev/urandom` and jwt's temp files (an open
  failure now raises instead of indexing nil), and `---@cast` after checks
  LuaLS can't follow (`json.response()` / `ngx.exit()` ending the request).

## 8. Chunk store and `/drive/v1` (storage-design.md §10 phases 1-2, 2026-12-02)

The prototype's whole-file blobs are replaced by the content-defined
chunk store of storage-design.md §4. The contract is `docs/drive-api.md`.
Code: `lua/drive/{v1,api,store,fsio,chunker,gc,fsck,config,io}.lua`,
FastCDC in `src/fastcdc/` (built into `libfastcdc.so` like BLAKE3).
Tools: `tools/drive/` (`flydrive.py` CLI, `drivelib.py`, the tests below,
`v1bench.py`, `h3bench.py`), `bin/drive-fsck`.

### 8.1 Durability and `sync` (drive.conf)

`sync = auto | on | off` (default `auto`) controls fsync of chunk files,
tus part/state files and the SQLite `synchronous` level.

- `on`: chunk files are fsynced before their row commits, and the tus
  chunk list is fsynced. SQLite runs `synchronous = FULL`.
- `off`: no fsync, and SQLite runs `synchronous = NORMAL` (WAL). After a
  crash the database is consistent, but the last transactions may be lost.
- `auto`: `off` when the drive root is on HAMMER2, `on` elsewhere.
  `config.lua` finds the filesystem from `mount -p`, by longest prefix,
  following null mounts.

**Why `off` is right on HAMMER2.** HAMMER2's fsync writes the file's
blocks but does not flush the volume header. Its own DESIGN notes say a
fast fsync is still to be implemented. After a power cut, the mount
recovers the last *filesystem* sync point, which is coherent and keeps
write order. So an fsync buys no durability there and costs throughput:
Pi tus uploads went from 24.7 MB/s with fsync to 44-53 MB/s without.
What keeps the store safe is ordering: a chunk file exists before its row
commits, and the sweeper unlinks before its commit. A recovered snapshot
can therefore hold a file without a row, which fsck reports as garbage,
but never a row without a file. **Unverified:** the HAMMER2 no-fsync path
has not been power-cut tested, because h2dev's drive root is UFS (`sync`
resolves to `on` there). A power-cut run on a HAMMER2 drive root is still
open.

### 8.2 Crash model

- **Negotiated upload** (`upload/start` → chunk PUTs → `finish`). Each
  chunk PUT stores the file, then records and pins the chunk
  (`upload_chunks.have = 1`). `finish` commits the version and all
  refcounts in one transaction. A crash anywhere leaves either the old
  state or the new one, plus a session that `upload/start` can resume.
- **tus** is chunked server-side. The `.lst` chunk list is trusted; the
  `.st` state file is not. `tus_begin` repairs a mismatch, or a missing or
  torn `.st` (seen after a real power cut), by restarting at the list's
  total. Each stored chunk is pinned in the same thread call that writes
  it (`fsio.tus_piece`: one thread-pool hop per received 1 MB piece).
- **GC.** A chunk is swept when `refs = 0`, `last_unref` is older than the
  grace period, and no `upload_chunks` row pins it. A chunk the user sent
  stays offered as present (`held`) until it is swept. The race tests
  check that a sweep never removes a chunk an open session listed as
  present.
- **Busy store.** When SQLite stays write-locked past its 5 s busy
  timeout, the request returns `503 unavailable` with `Retry-After`,
  which clients retry (drive-api.md §12). It used to return 500.
- **fsck.** `bin/drive-fsck [--fix] [--grace S] [--verify]` checks:
  refcounts against versions and manifests, chunk rows against files,
  manifests, the search index and session leftovers. It also runs
  garbage-only daily from the GC timer (`fsck_every`).

### 8.3 Tests (h2dev, 2026-12-02)

| Suite | Result |
|---|---|
| `tools/drive/test-drive.sh` (tus) | 22/22 (h2dev and Pi) |
| `tools/drive/test-api.sh` (every endpoint and error, drive-api.md) | 270/270 (h2dev and Pi) |
| `tools/drive/test-cli.sh` (`flydrive.py`; 10k-file tree re-upload sends 0 bytes) | 16/16 |
| `test_crash.py --only kill` (SIGKILL every worker 3× during uploads) | 6/6, 481 acknowledged files intact |
| `test_crash.py --only power` (QMP `system_reset` during uploads) | 8/8: fsck clean, 163 acknowledged files intact, negotiated and tus uploads resume |
| `test_crash.py --only gc` (power cut mid-sweep, 7114 garbage chunks) | 9/9: cut with 5614 left, fsck 0 errors, live files intact, `--fix` → clean |
| `test_crash.py --only race` (pin/held orderings + 35 s of writers against a back-to-back zero-grace sweeper) | 10/10 |

Each power cut on h2dev needs a manual `fsck -y /` of the guest's UFS
root (soft updates inconsistency). `test_crash.py` does that over the
serial console.

### 8.4 Pi measurements (kernel #26, AOR libc, drive root on HAMMER2 RAID6)

| Run | MB/s | nginx ms/MB |
|---|---|---|
| tus upload, 8 clients, 64 MB files, 8 MB PATCHes (`bench.sh`), 4 runs | 43.2-51.6 | 50-61 |
| negotiated upload, 8 clients, 64 MB files (`v1bench.py up`) | 26.7 (Python client bound) | 47 |
| download, 4 parallel GETs of a 64 MB file, 40 s (`v1bench.py down`) | 98.8 | 20 |

Against §6.1 (31-37 MB/s, 45-47 ms/MB), tus upload throughput is higher.
CPU per MB is 10-30% worse. Against §6.3's 35-38 ms/MB on the same
kernel it is about 1.5× worse. The Pi is CPU-saturated during these runs
(busy 365-375% of 400). The cost the chunked path adds, measured with a
LuaJIT microbenchmark: FastCDC 4.3 ms/MB and the copy of each 1 MB piece
into the thread-pool VM 2.2 ms/MB (BLAKE3 3.5 ms/MB, the prototype paid
that too). On top of that come one file create plus rename and one
SQLite transaction per ~1 MB chunk. Download meets the ≥ 90 MB/s exit
criterion. `v1bench.py` reads nginx CPU over the whole run, start-up
included, while `bench.sh` reads only its middle, so 20 ms/MB on download
is an upper bound.
