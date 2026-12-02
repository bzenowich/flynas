# FlyNAS Drive: storage design, features and development plan

Status: proposal, 2026-12-01. This builds on the tus prototype in
`docs/drive.md` (data path, measurements, code layout §7) and the language
decision in `docs/fileserver-language.md`: everything below runs inside
FlyNAS's OpenResty, in LuaJIT, with the hot loops in C through the FFI.
Target: an on-prem Google Drive / Seafile / Dropbox for 10-50 users on one
Raspberry Pi 4 (4× Cortex-A72 at 1.2 GHz, no AES/SHA/PMULL instructions,
GbE, hammer2 RAID6 on 4 USB SSDs, Adiantum encryption at rest).

## 0. Recommendations in one page

1. **Storage: a content-addressed chunk store with versioned manifests.**
   Files are cut into variable-size chunks by content-defined chunking
   (FastCDC: 256 KB min, 1 MB average, 4 MB max), each stored once under its
   BLAKE3 hash. A file version is a manifest (an ordered list of chunk
   hashes). Dedup happens as chunks arrive: a chunk the store already has
   is a reference count, not a write. Every change makes a new version,
   which is what makes trash, history and deletion protection cheap.
2. **Primary API: our own Dropbox-style REST API** (`/drive/v1`), designed
   for the chunk store: an upload asks which chunks the server lacks and
   sends only those, a cursor-based change feed serves sync clients, and
   downloads support Range. The web UI, the CLI and a later sync client
   all use it. The current tus endpoint stays as a compatibility path.
3. **S3: not the primary interface, but worth a small gateway later**
   (phase 7) for backup tools (restic, rclone, Kopia, Synology Hyper
   Backup, Veeam). Take from Backblaze B2 its best idea, **Object Lock**
   (versions that cannot be deleted before a retain-until date), and build
   it into the core store so that Drive folders get it too, not only S3
   buckets. Don't implement B2's native API: it mandates SHA-1 per upload
   and few tools need it when S3 is offered.
4. **HTTP/3 (QUIC): support it, but don't make the protocol depend on it.**
   The API uses plain HTTP semantics (idempotent chunk PUTs, Range GETs),
   so the same requests work over HTTP/1.1, 2 and 3. QUIC helps phones on
   Wi-Fi and cellular (no head-of-line blocking, connection migration,
   0-RTT), but on DragonFly every QUIC packet is a system call (no
   `recvmmsg`/`sendmmsg`, no UDP GSO/GRO) and the Pi is already
   CPU-bound on uploads. HTTP/3 is advertised with `Alt-Svc` once a
   measurement shows what it costs per MB; kernel batching work comes
   first if it is too expensive (§6).
5. **Crypto on the wire: ChaCha20-Poly1305, not Adiantum.** Adiantum is a
   disk-sector mode (length-preserving, unauthenticated) and is not
   usable as a transport cipher. Its transport sibling is the TLS 1.3 /
   QUIC suite `TLS_CHACHA20_POLY1305_SHA256`, which the server already
   prefers (drive.md §5.1). Same family, same reason: the A72 has NEON
   but no AES instructions (ChaCha20-Poly1305 213 MB/s per core vs
   AES-128-GCM 47).
6. **Web front-end: standard DOM, not Clay/WASM canvas.** A responsive,
   zero-build HTML + ES-module UI (installable as a PWA) for PC and
   mobile browsers. Clay is fine for the admin console, but a file
   browser needs native file pickers, drag and drop, text selection,
   accessibility and the mobile share sheet. Hashing and chunking run in
   the browser (BLAKE3 + FastCDC in WASM in a Web Worker), so the Pi
   receives only chunks it lacks.

## 1. Constraints that shape the design

Measured on the Pi (drive.md §2, §6.1; fileserver-language.md §3):

| Cost | Number | Consequence |
|---|---|---|
| Upload over HTTPS (ChaCha20), CPU-bound | 31-37 MB/s, ~45 ms CPU per MB | Every byte not sent is the biggest saving: dedup before transfer, client-side hashing |
| Upload over plain HTTP | ~50 MB/s, 23 ms/MB | TLS costs ~half of upload CPU; most of the rest is kernel (receive, hammer2, thread hand-off) |
| Download over HTTPS | 104 MB/s (fills GbE), 11 ms/MB | Downloads are cheap; don't add per-byte work to them |
| BLAKE3 C+NEON, 1 core | ~281 MB/s | Server-side verification of every chunk is affordable (~3.5 ms/MB) |
| SHA-256 (OpenSSL, no SHA instructions) | ~83-108 MB/s | Avoid protocols that require SHA-256 or SHA-1 over every body (S3 SigV4 signed payloads, B2 native) |
| ChaCha20-Poly1305 vs AES-128-GCM | 213 vs 47 MB/s per core | ChaCha20 everywhere: TLS, QUIC |
| ECDSA P-256 sign | 6621/s per core | Handshakes are not the problem (998/s measured); keep the ECDSA cert |
| Adiantum on encrypted RAID6 | 51-53 MB/s write, 114-156 read | At-rest encryption is below hammer2; the file server stores plaintext above it |
| GENET NIC | TX/RX checksum offload (kernel #26), no TSO/LRO, no UDP GSO | TCP gets large reads from the kernel; QUIC gets one packet per syscall |

Users: 10-50, mostly LAN plus some remote phones and laptops. The
working set is documents and photos with some large media. SQLite (WAL) is
enough for the metadata at that scale.

## 2. Feature list

**MVP (phases 1-3): a usable personal Drive**
- Folders: create, rename, move, copy, delete to trash, restore.
- Upload of any size, resumable, deduplicated at chunk level; folder
  upload; drag and drop; upload from the phone camera roll and share sheet.
- Download with Range (video seeking, resumed downloads), and folders as a
  zip stream.
- Version history per file: list, download and restore old versions.
- Trash with automatic purge after N days (default 30).
- Previews done by the browser: images, PDF, audio, video (Range
  streaming, no transcoding on the Pi), text and Markdown, code.
- Thumbnails, generated by the uploading client and stored as small
  side objects.
- Name search (SQLite FTS5).
- Per-user quota and usage display.
- Login with the existing FlyNAS session and OIDC; personal API tokens.

**v1 (phases 4-6): a team Drive**
- Shared folders with users and groups (viewer, commenter, editor, owner).
- Public links with expiry, password and download-only or upload-only
  ("file request") modes.
- "Shared with me", recent files, starred files.
- Change feed and long-poll for sync clients; a reference CLI that syncs.
- Activity log per folder (who changed what).
- **Deletion protection** per folder: version retention policies and
  Object Lock-style retain-until dates (governance and compliance modes,
  §8.3), which make ransomware-proof backups.
- HTTP/3 for clients that support it, if the measurements allow (§6).

**Later (phases 7+)**
- S3-compatible gateway for backup tools, with Object Lock (§8).
- WebDAV, for native mounting from Windows, macOS, Linux and iOS Files
  apps.
- Desktop sync client (native API, chunk-level delta sync).
- Content search over text the client extracts at upload.
- Office documents edited in an app VM (Collabora/OnlyOffice through WOPI),
  using the existing FlyNAS app VMs.
- Opt-in end-to-end encrypted folders (client-side keys; no server dedup
  or previews there).

**Out of scope:** server-side transcoding, server-side OCR or ML, and
real-time co-editing outside an app VM. The Pi has no CPU for these.

## 3. Architecture

```
 browser (PWA)          CLI / sync client         backup tools (later)
 BLAKE3+FastCDC WASM    BLAKE3+FastCDC native     restic, rclone, Kopia
        \                      |                        /
         \__ HTTPS: h1.1 / h2 / h3, ChaCha20-Poly1305 _/
                               |
   nginx (OpenResty) ── conf/: one-line require() per location
     │  /drive/v1/*  (native API)     /s3/* (gateway, phase 7)
     │  /drive/api/tus (compat)       /dav/* (WebDAV, later)
     │
   lua/drive/*  : auth, routing, policy, JSON           (worker)
     │  ngx.run_worker_thread("drive", ...)  plain values only
     ▼
   lua/drive/fsio.lua, store.lua + C via FFI            (thread pool)
     │  BLAKE3, FastCDC, write/fsync/rename, SQLite
     ▼
   drive root on hammer2 RAID6  (dm-crypt Adiantum below)
     chunks/ab/cd/<blake3>   immutable chunk files
     drive.db                metadata (WAL)
     tmp/                    in-flight chunk uploads
```

The rules from drive.md §7.2 apply: no logic in nginx config, functions
that run in the pool take and return only plain values, and each FFI
binding has one owner module, with its cdata types in `types/`.

## 4. Storage model

### 4.1 Chunks

- **Chunking:** FastCDC with fixed protocol parameters (min 256 KB,
  average 1 MB, max 4 MB, normalization level 2, a published gear table).
  The parameters are part of the protocol, so every client produces the
  same chunks for the same bytes. That is what lets an edit in the middle
  of a large file re-upload only one or two chunks, and lets dedup work
  across clients. Seafile uses the same technique with ~1 MB chunks;
  Dropbox uses fixed 4 MB blocks, which loses dedup when bytes are
  inserted. A file under 256 KB is one chunk.
- **Identity:** a chunk's ID is the BLAKE3-256 of its plaintext bytes.
- **Storage:** one file per chunk, `chunks/ab/cd/<64 hex>`, written to
  `tmp/` and renamed into place after `fsync`. Chunks are never modified,
  so a reader never sees a partial chunk and backups can copy them while
  they are in use. At 1 MB average, 1 TB is ~1M files in 65,536
  directories (~15 per directory), which hammer2 handles easily. Packing
  chunks into larger files (restic/git style) would save inodes but needs
  a repacking GC. Revisit only if inode counts or `fsync` rates measure
  badly.
- **Compression:** none in the file server. Most bulk data (photos,
  video, archives) is already compressed, and the CPU is better spent on
  TLS. hammer2's per-directory LZ4 can be measured on `chunks/` later; it
  is transparent to this design.
- **Encryption at rest:** provided by the Adiantum dm-crypt layer below
  hammer2 (`../hammer2-raid6/docs/encryption.md`). The file server stores
  plaintext above it, so dedup and previews work. Opt-in end-to-end
  folders (later) store client-encrypted chunks that dedup only against
  themselves.

### 4.2 Manifests, versions and the namespace

```sql
-- the tree; one row per file or folder, per namespace (a user's drive or a shared folder)
nodes(id, ns_id, parent_id, name, kind,        -- kind: file|folder
      cur_version, created, mtime, deleted_at,  -- deleted_at set = in trash
      UNIQUE(ns_id, parent_id, name) WHERE deleted_at IS NULL)
-- every content state a file has had
versions(id, node_id, manifest, size, mtime, created, author_id,
         retain_until, hold)                    -- deletion protection, §8.3
-- a manifest is the ordered chunk list, stored once per distinct content
manifests(hash PRIMARY KEY,                     -- BLAKE3 of the packed chunk list
          size, nchunks, chunks BLOB)           -- packed 32-byte hashes + u32 lengths
chunks(hash PRIMARY KEY, size, refs, created, last_unref)
journal(seq INTEGER PRIMARY KEY, ns_id, node_id, op, at)   -- change feed
uploads(id, user_id, ns_id, parent_id, name, manifest, size, expires)
tokens, shares, links, retention_policies, quotas ...
```

- **File content hash** (what the API reports, like Dropbox's
  `content_hash`): the manifest hash. It is computed from the chunk list
  without reading data back, and identical content gives an identical
  value on every client, because the chunker is fixed. A whole-file
  BLAKE3 is optional metadata when a client supplies it.
- A new upload, an edit or a restore creates a `versions` row and moves
  `nodes.cur_version`. A rename or move changes only `nodes`. A copy
  creates a node pointing at the same manifest: no data I/O at all.
- **Reference counting:** `chunks.refs` counts the distinct manifests
  that use a chunk, and a manifest is alive while any version uses it.
  Counts change in the same SQLite transaction as the version row, so
  they cannot drift on a crash. `bin/drive-fsck` recomputes them from
  scratch and compares.

### 4.3 Dedup as chunks arrive, and its security rules

1. The client sends the manifest (chunk hashes and sizes) first. The
   server answers with the chunks it needs.
2. **A chunk may be skipped only if this user has already proven they
   hold it:** it is referenced by a version in a namespace they can read,
   or they uploaded it earlier. Otherwise it must be uploaded even if the
   store already has it. That closes two holes:
   - **Hash as capability:** claiming another user's hash must not hand
     over the file (the Dropbox "Dropship" problem; see
     `drive.md` §1.2).
   - **Existence oracle:** "server already has this chunk" must not reveal
     whether another user holds a known file.
3. **Every uploaded chunk is hashed by the server as it arrives** (BLAKE3
   NEON, ~3.5 ms/MB) and rejected on mismatch. If the hash is already in
   the store, the bytes are dropped and only the reference count grows:
   storage is still deduplicated across users, only the bandwidth saving
   is per user.
4. The result: re-uploading, moving, copying or renaming known content
   costs no transfer. An edited file costs only its changed chunks.
   Photos synced from two family members' phones are stored once.

### 4.4 Garbage collection and the delete race

drive.md §4 records a race: a delete unlinks a blob while a concurrent
upload decides the blob exists. The chunk store fixes it structurally:

- An upload session **pins** the chunks it listed (an `uploads` row with
  an `expires` time), so they count as referenced until commit or expiry.
- A count reaching 0 only sets `last_unref`. A background sweeper (an
  nginx timer in one worker, its file work in the thread pool) deletes a
  chunk when `refs = 0`, it is not pinned, and `last_unref` is older than
  a grace period (1 h). It rechecks inside the transaction, then unlinks.
- Trash purge, version expiry and abandoned-upload expiry are the only
  things that lower counts, and all of them respect deletion protection
  (§8.3).

### 4.5 Migration from the prototype

The current store has whole-file blobs (`blobs/ab/<blake3>`) and a
`files` table. A one-shot migration chunks every blob with the same
FastCDC code, writes chunks and manifests, creates nodes and versions,
and then removes the blobs. Prototype data is test data, so starting
fresh is also acceptable.

## 5. Native API (`/drive/v1`, Dropbox-style)

Style: like Dropbox API v2. Metadata calls are `POST` with a JSON body and
a JSON result (no URL-escaping issues with names, easy to batch); content
calls carry raw bytes. Paths or IDs are both accepted (`"path":
"/Photos/2026"` or `"id": "n:1234"`). Errors are JSON with a stable
`error.tag`.

Auth: the FlyNAS session cookie plus CSRF header for the web UI;
`Authorization: Bearer <token>` for everything else (personal access
tokens now, OAuth2 authorization-code with PKCE through the existing OIDC
code later, scoped `files.read`, `files.write`, `sharing`).

### 5.1 Metadata

| Endpoint | Purpose |
|---|---|
| `POST /drive/v1/files/list` `{path, limit, include_deleted}` → `{entries, cursor, has_more}` | list a folder |
| `POST /drive/v1/files/list/continue` `{cursor}` | next page, or changes since the cursor |
| `POST /drive/v1/files/get_metadata` | one entry: `id`, `name`, `path`, `size`, `content_hash`, `rev`, `mtime`, `server_modified` |
| `POST /drive/v1/files/create_folder`, `move`, `copy`, `delete`, `restore` | tree operations; batch variants take arrays |
| `POST /drive/v1/files/list_revisions`, `restore_revision` | version history |
| `POST /drive/v1/files/search` `{query, path}` | FTS5 over names (and client-supplied text later) |
| `GET /drive/v1/changes/longpoll?cursor=…&timeout=60` | answers `{changes: true}` when the journal passes the cursor; the sync client then calls `list/continue` |

`rev` is the version ID; write calls accept `{"if_rev": …}` so two clients
editing one file produce a conflict copy rather than a silent overwrite.

### 5.2 Upload

```
1. POST /drive/v1/upload/start
   {path, size, mtime, chunks: [[hash, len], ...], mode: add|overwrite|update, if_rev}
   → {upload_id, need: [indexes of chunks to send], chunk_url}
2. PUT /drive/v1/upload/<upload_id>/chunk/<hash>     (body = chunk bytes, ≤ 4 MB)
   → 201 (stored) | 200 (already had it) | 422 (hash mismatch)
   Any order, in parallel (4-8 at a time), retried individually.
3. POST /drive/v1/upload/<upload_id>/finish  → file metadata
```

- A chunk PUT is idempotent and small, so a broken connection costs at
  most 4 MB. There is no byte-offset state to persist, which removes the
  tus state-file machinery from the main path (it stays for tus).
- Small files (one chunk) get a single-request shortcut:
  `PUT /drive/v1/files/content?path=…` with the body and an optional
  `Drive-Content-Hash` header.
- Large folders: `upload/start` accepts many files at once and returns
  one `need` list, so a re-upload of 10,000 already-present photos is a
  handful of JSON requests.
- **tus stays** (`/drive/api/tus`) for simple clients and third-party tus
  libraries. The server runs FastCDC over the incoming stream (the gear
  hash is cheap next to TLS), so tus uploads land in the same chunk store.

### 5.3 Download

- `GET /drive/v1/files/content?id=…[&rev=…]` with `Range`: Lua maps the
  range onto the manifest and streams the chunk files. The reads run in
  the thread pool, in 1-4 MB pieces, with the next read ahead of the
  send. Single-chunk files keep the current fast path (`ngx.exec` to the
  internal static location), which is most files by count.
- `GET /drive/v1/chunks/<hash>` returns one chunk, for clients that only
  fetch what they lack (sync clients, the browser cache). The content is
  immutable, so responses carry `Cache-Control: private, immutable`. The
  same possession rule applies: the hash must be reachable from something
  the caller can read.
- `POST /drive/v1/files/download_zip` streams a folder as a zip (stored,
  no compression).
- **Risk to measure early:** whole-file downloads through Lua instead of
  the static module. The target is to stay near 100 MB/s on GbE; the
  fallback is a small C module or `aio threads` per chunk (drive.md §3).

### 5.4 Sharing

`/drive/v1/sharing/*`: share a folder with users or groups and a role;
create, list and revoke links (expiry, password, `download`, `view`,
`upload_only`); a public link page at `/s/<token>` served by the same web
UI.

## 6. Transfer protocol and HTTP/3

### 6.1 What QUIC buys

- No head-of-line blocking across streams. Parallel chunk PUTs on a lossy
  phone link don't stall each other the way they do on one TCP connection
  under HTTP/2.
- Connection migration (Wi-Fi to cellular without restarting uploads),
  and 0-RTT resumption for quicker app starts.
- These benefits are for remote and mobile clients. On the LAN, TCP over
  GbE with HTTP/1.1 or 2 is already near line rate for downloads.

### 6.2 What it costs on the Pi

- **One system call and one trip through the stack per ~1.2-1.4 KB
  packet.** Checked in nginx 1.25.3's source (`src/event/quic/`):
  - **Send:** nginx uses UDP GSO (`UDP_SEGMENT`, one `sendmsg` carrying up
    to 64 KB that the kernel splits into datagrams) when its configure
    test finds it. Otherwise it makes one `sendmsg` per datagram. The
    test is only in `auto/os/linux`, so a DragonFly build never looks.
  - **Receive:** nginx makes one `recvmsg` per datagram on every OS,
    Linux included. It does not use `recvmmsg` or `UDP_GRO`.
  - **What DragonFly has:** no `sendmmsg`/`recvmmsg` (in neither the
    kernel nor libc), no UDP socket options at all, no software GRO
    layer, and GENET has no segmentation offload.

  That is ~750 receive calls per MB of upload, plus the ACKs sent,
  against a handful of large `read`s over TCP. The Pi's uploads are
  already CPU-bound at ~45 ms/MB, mostly in the kernel.
- QUIC encrypts per packet: the same ChaCha20-Poly1305, plus a ChaCha20
  call per packet for header protection. Loss recovery and congestion
  control move from the kernel into nginx.
- On Linux servers, nginx and other QUIC stacks typically use noticeably
  more CPU per byte than TCP+TLS even with GSO. Expect worse on the Pi
  until measured.
- Browsers start with HTTP/1.1 or 2 and switch only after an `Alt-Svc`
  header. UDP 443 must also be open (router forwarding as well as TCP for
  remote use). Some browsers handle QUIC with privately trusted
  certificates differently from TCP TLS; this has to be tested with
  FlyNAS's own CA and with a Let's Encrypt certificate.

### 6.3 Plan

1. **Protocol independence now.** Nothing in §5 depends on the HTTP
   version: chunk PUTs and Range GETs are plain HTTP. HTTP/2 is already
   on.
2. **Measurement spike (phase 2):** build nginx with
   `--with-http_v3_module`. OpenResty 1.25.3.1 (nginx 1.25.3) has it,
   using nginx's OpenSSL compatibility layer (no 0-RTT). Native use of
   OpenSSL 3.5's QUIC server API needs a newer nginx (to verify; this
   argues for moving to a newer OpenResty). Measure on the Pi: upload and
   download MB/s and ms CPU per MB, h3 against h2, with `tools/drive/bench.sh`
   extended for h3 (curl with HTTP/3, or `aioquic`).
3. **Kernel work if the cost is per packet,** in our DragonFly fork,
   in this order:
   - **UDP GSO (`UDP_SEGMENT`)** for sends (downloads). nginx already
     uses it; its configure test only needs to run on DragonFly too.
     Checksums are left to GENET's TX offload.
   - **UDP GRO (`UDP_GRO`)** for receives (uploads, the Pi's bottleneck).
     It needs software GRO in the receive path, and an nginx patch,
     because nginx never asks for it.
   - **`recvmmsg`/`sendmmsg`** last: cheap to add and useful to other
     software, but nginx doesn't call them.
4. **Enable `Alt-Svc: h3`** only when h3 uploads cost no more than ~1.3×
   h2 per MB on the Pi, or for remote clients only. Until then HTTP/3 is
   off by default and can be turned on in `drive.conf`.

### 6.4 TLS and QUIC primitives (the "Adiantum" question)

- **Adiantum is not a transport cipher.** It is a wide-block,
  length-preserving, *unauthenticated* mode for disk sectors (XChaCha12 +
  NH + Poly1305 as a hash). A transport needs an AEAD. The transport
  member of the same ChaCha family is **ChaCha20-Poly1305**, which TLS 1.3
  and QUIC both use as `TLS_CHACHA20_POLY1305_SHA256`. QUIC header
  protection then also uses ChaCha20. The rationale is the same as
  Adiantum's: fast with NEON, no AES instructions needed.
- **Already in place** (drive.md §5.1, §6):
  - server cipher order with ChaCha20 first, so even clients that prefer
    AES-GCM get ChaCha20 (with QUIC, nginx's `ssl_conf_command
    Ciphersuites` order must be checked to apply the same way);
  - OpenSSL 3.5.9 with arm64 NEON asm (ChaCha20-Poly1305 at 213 MB/s per
    core);
  - an ECDSA P-256 certificate, fast with asm at 6621 signs/s.
- **To measure:**
  - **Key exchange.** OpenSSL 3.5 and current browsers default to hybrid
    post-quantum X25519MLKEM768, which costs more per handshake than
    X25519 alone. X25519 is plain C on aarch64 while P-256 has asm, so
    the cheapest group might be P-256. Pick the server group order by
    measurement, keeping the hybrid group if handshake rates allow:
    with session resumption, handshakes are rare.
  - **Session resumption** (tickets, rotated keys) and long keep-alive,
    so phones don't do a full handshake per sync.
- Rejected: AES-GCM preference (4.5× slower here), and RSA certificates
  (slow signing, larger handshakes).

### 6.5 Spike results (Pi 4, 2026-12-02)

Setup:
- `ONLY=nginx-h3 bin/arm-flynas-runtime` builds the same OpenResty 1.25.3.1
  plus `--with-http_v3_module` (OpenSSL 3.5.9 through the compat layer).
- It ran as a separate one-worker nginx on port 8443, TCP and UDP, with
  `quic_gso on` (a no-op on DragonFly, §6.2).
- TLS 1.3 with FlyNAS's ChaCha20-first order. `$ssl_cipher` in the access
  log confirmed `TLS_CHACHA20_POLY1305_SHA256` for both h2 and h3.
- Downloads were a static 256 MB file (sendfile on, but TLS copies anyway).
  Uploads went to a Lua location that reads the whole body into memory and
  returns 204.
- Clients ran on the LAN host: curl 8.5 `--http2` for h2, and
  `tools/drive/h3bench.py` (aioquic 1.9.2) for h3, one connection per
  client, requests one after another.
- CPU is the nginx worker's TIME delta, run under the Pi lock.

| Test | h2 MB/s | h2 ms/MB | h3 MB/s | h3 ms/MB | h3/h2 CPU |
|---|---|---|---|---|---|
| GET 1 × 256 MB | 77.3 | 8.1 | 36.8\* | 10.5 | 1.30 |
| GET 4 clients × 256 MB | 69.2 | 8.0 | 56.2\* | 11.2 | 1.40 |
| PUT 32 × 4 MB, 1 client | 49.3 | 15.4 | 14.1\* | 30.4 | 1.97 |
| PUT 4 clients × 16 × 4 MB | 63.7 | 15.1 | 22.1\* | 32.1 | 2.13 |
| PUT 1 × 64 MB | | | 9.6\* | 85 | |

\* The h3 MB/s figures are bound by the Python client: aioquic used as
much CPU as wall time. Read the **ms/MB** columns, which are server-side.

The same mix measured system-wide with `kern.cp_time`, 128 MB of uploads:
- h2: user 1.07 s, sys 1.54 s, intr 0.32 s.
- h3: user 2.42 s, sys 2.51 s, intr 0.69 s.

Both user (nginx's QUIC stack, per-packet crypto and ACKs) and kernel
(one `recvmsg` per datagram) roughly double. For downloads, h3 adds
about 15% in each.

Findings:
- **Downloads are within the 1.3× gate** (1.3-1.4×), even without UDP
  GSO.
- **Uploads cost about 2× h2 per MB**, and h3 MB/s was capped by the
  Python client. This is the Pi's bottleneck direction, so HTTP/3 stays
  off (§6.3 step 4). Phase 5's work is decided by uploads: receive-side
  batching (UDP GRO plus an nginx patch, or `recvmmsg`) before GSO.
- **nginx 1.25's QUIC body path is superlinear in body size** when the
  whole body is buffered: 57 ms/MB at 16 MB, 99 at 64 MB, 300 at 256 MB.
  Drive's requests are at most 8 MB (tus PATCH) or 4 MB (chunk PUT), so
  the table uses 4 MB bodies. This is still a reason to move to a newer
  nginx before turning h3 on.
- With AES-256-GCM negotiated (the first run, before ChaCha20 order was
  set), every row was 2-4× more expensive: h2 GET 31 ms/MB, h2 PUT
  41 ms/MB. The ChaCha20-first order matters as much as the protocol.
- `ngx.req.socket()` raises on h2 and h3 requests in this lua-nginx-module.
  The streaming tus PATCH and chunk PUT readers would need
  `ngx.req.read_body()` or a newer module to run over h3.

## 7. Web front-end (PC and mobile browsers)

- **Technology:**
  - plain HTML, CSS and ES modules, served as static files by nginx: no
    bundler, the same zero-build idea as the Lua side;
  - a small component set (file list or grid, breadcrumb, upload queue,
    preview pane, share dialog);
  - the one built artifact is the WASM hashing and chunking module
    (BLAKE3 + FastCDC, from the same C sources the server uses), built
    alongside `ui/build.sh`.
- **Layout:**
  - **desktop:** list or grid with columns, multi-select, keyboard
    shortcuts, drag and drop of files and folders
    (`webkitGetAsEntry`), and a right-hand preview and details pane;
  - **mobile:** one column, a bottom action bar, long-press to select,
    full-screen previews with swipe;
  - one responsive codebase.
- **Upload pipeline in the browser:**
  1. pick files, or drop them, or use the PWA share target;
  2. a Web Worker streams each `File` through the WASM chunker and hasher,
     building the manifest without loading the file into memory;
  3. `upload/start`, then send only the `need` chunks with a small window
     of parallel `fetch` PUTs;
  4. show per-file progress, pause and resume;
  5. save the queue state in IndexedDB so a reload resumes the upload.

  Thumbnails come from `createImageBitmap` and a canvas, and video posters
  from a `<video>` frame, both uploaded as side objects.
- **PWA:**
  - installable, with an app shell cached by a service worker;
  - a Web Share Target, so "Share → FlyNAS" works from the Android
    gallery;
  - limitation: iOS Safari has no share target and no reliable background
    upload, so large phone backups need the app to stay open, or a native
    or WebDAV-capable app later.
- **Previews:** the browser's own viewers (img, video and audio with
  Range, PDF via `<iframe>`/pdf.js, text). HEIC needs the client to make a
  JPEG preview at upload.
- **Admin integration:** Drive gets a link in the existing Clay admin UI,
  and user management, quotas and retention policies live there.

## 8. S3: ideal or overkill?

### 8.1 Arguments

For an S3 gateway:
- the backup ecosystem speaks S3: restic, rclone, Kopia, Duplicati, Hyper
  Backup, Veeam, Proxmox Backup (sync targets), Arq;
- Object Lock in S3 gives ransomware-proof backups that tools already
  understand.

Against S3 as *the* Drive interface:
- **flat namespace:** prefixes, not folders, so rename or move of a
  folder means N copies;
- no change feed;
- no sharing model;
- no chunk-level dedup negotiation, because S3 uploads whole objects or
  parts;
- **cost on this CPU:** SigV4 signs every request with HMAC-SHA256. Signed
  payloads (`x-amz-content-sha256`), Content-MD5 or the newer default
  checksums (AWS SDKs since 2025 send CRC32/CRC64NVME trailers in
  `aws-chunked` bodies by default) mean extra per-byte work. SHA-256 runs
  at ~100 MB/s here, which would add ~10 ms/MB to uploads. CRC32 is cheap
  with the A72's CRC instructions (`crc32cx` is already used);
- the API surface is large (ACLs, multipart, versioning, lifecycle, tagging,
  presigned URLs, error XML), and compatibility bugs are the norm for
  S3-compatible servers.

### 8.2 Recommendation

- **Not in the MVP.** The web UI, the native API, the CLI and the later
  sync client cover users.
- **Phase 7: an S3 gateway subset** that backup tools need:
  - bucket list, create and delete;
  - object GET, HEAD, PUT and DELETE, ListObjectsV2;
  - multipart upload;
  - versioning, ListObjectVersions, Object Lock (bucket default retention
    plus per-object retain-until and legal hold);
  - presigned GET;
  - payload handling: `UNSIGNED-PAYLOAD` and `aws-chunked` with CRC32 or
    CRC32C trailers. A signed payload hash is verified only when the
    client sends one, and is priced in §1.

  Each bucket is a namespace in the same chunk store. Uploads are chunked
  server-side by FastCDC, so backups dedup against each other (restic
  already dedups internally, so expect modest gains there). Credentials
  are per-user access keys made in the UI.
- **Not B2 native.** B2's native upload requires `X-Bz-Content-Sha1`
  (SHA-1, ~57-200 MB/s here, or `do_not_verify`), and B2's own clients
  speak S3 too. What we take from B2 is the model:
  - every bucket versioned;
  - "hide" markers instead of deletion;
  - lifecycle rules;
  - Object Lock.

### 8.3 Deletion prevention in the core (for Drive too)

Built into `versions` rather than the S3 layer, so a Drive folder can be
protected as well:

- **Version retention policy per namespace or folder:** keep all versions
  for N days and at most M versions. A delete moves the file to trash and
  the trash purge respects the policy.
- **Retain-until per version** (S3 Object Lock):
  - *governance mode*: only an admin with an explicit bypass can shorten it;
  - *compliance mode*: nobody can, through any API.
  - Legal hold: an indefinite flag.
- **What it protects against:** a ransomware-infected client or a stolen
  token overwriting or deleting files. The old versions stay restorable.
- **Limit, stated in the UI:** the Pi's root user can still destroy data
  (drive the disks, edit `drive.db`). Against that threat, protected data
  needs a copy off the box: replication to a second FlyNAS or to B2 or S3
  with Object Lock (a later item, which the S3 client side of restic or
  rclone in an app VM can already do).

## 9. Other access methods

- **WebDAV (later):** native mounting on Windows, macOS, Linux, iOS Files
  apps and Android file managers, with no client to write. It maps well
  onto nodes and versions. Uploads are whole-file `PUT`s, chunked
  server-side, so they dedup on storage but not bandwidth. Write it in Lua
  over the same store (nginx's dav module cannot serve a chunk store).
- **Sync client (later):**
  - the native API's change feed and long-poll, chunk-level delta in both
    directions, and conflict copies on `if_rev` failure;
  - the reference Python CLI from phase 2 is its prototype;
  - interim option: rclone against the S3 gateway or WebDAV, without
    dedup negotiation.

## 10. Development plan

Each phase ends with tests on h2dev and on the Pi, and `bin/check` clean.

| Phase | Content | Exit criteria |
|---|---|---|
| **0 (done)** | tus prototype, BLAKE3 FFI, thread pool + kqueue fix, ChaCha20-first TLS, OpenSSL 3.5 asm, LuaLS type checking | drive.md |
| **1. Chunk store** | FastCDC in C (`src/fastcdc/`, FFI), with test vectors; chunk files + `nodes`/`versions`/`manifests`/`chunks`/`journal` schema; refcounts in the commit transaction; pins + sweeper GC; `bin/drive-fsck`; tus path chunks server-side; migration of prototype blobs | crash tests (kill nginx and power-cut the guest during uploads and GC, then fsck clean); delete/upload race test; dedup ratio test (same file twice, edited file → only changed chunks stored); tus test 22/22 still passes; Pi MB/s and ms/MB no worse than drive.md §6.1 |
| **2. Native API v1 + CLI** | `/drive/v1` metadata, upload negotiation, chunk PUT, download with Range over chunks, change feed + long-poll, tokens, quotas; `tools/drive/flydrive.py` reference CLI (put, get, ls, mv, sync-down); **HTTP/3 spike** (§6.3 step 2) | API test suite (Python) for every endpoint and error; re-upload of a 10k-file tree transfers ~0 bytes; download ≥ 90 MB/s on the Pi; written h3 vs h2 numbers |
| **3. Web UI (MVP)** | responsive file browser, WASM chunker/hasher worker, resumable upload queue, previews, trash, versions, search, PWA shell + share target | Puppeteer tests on desktop and phone viewports (`tools/uitest/`); manual test on an Android phone and an iPhone; 1 GB upload from a browser on the LAN with a reload in the middle resumes |
| **4. Sharing** | shared folders, groups, roles, public links, file requests, shared-with-me, activity log | permission matrix tests (each role × each operation, including chunk GETs by hash); link expiry and password tests |
| **5. HTTP/3 production** | depending on the spike: kernel `sendmmsg`/`recvmmsg`, then UDP GSO; newer OpenResty if needed; `Alt-Svc` on; resumption tuning | h3 ≤ 1.3× h2 CPU per MB on the Pi, or a documented decision to keep it off for LAN |
| **6. Deletion protection** | retention policies, retain-until, governance and compliance modes, legal hold, ransomware restore flow (restore a folder to a point in time) | tests that no API (user, admin, S3 later) can remove a locked version; GC never collects a locked chunk; point-in-time folder restore |
| **7. S3 gateway** | the §8.2 subset, access keys, aws-chunked + CRC trailers, Object Lock mapped onto §8.3 | restic, rclone and Kopia backup + restore + check runs; s3-tests subset for the implemented operations; Object Lock refuses deletes from rclone/aws-cli |
| **8+.** | WebDAV; desktop sync client; content search over client-extracted text; WOPI office editing in an app VM; E2E folders; off-box replication | per feature |

Phases 1-2 status (2026-12-02): done; details and numbers in
`docs/drive.md` §8, contract in `docs/drive-api.md`.
- Crash tests (worker kill, guest power cut during uploads and during
  GC), the race test, dedup, tus 22/22, API 270/270, CLI 16/16 with a
  0-byte 10k-file re-upload, and `bin/drive-fsck` all pass on h2dev. tus
  and API also pass on the Pi.
- Pi download: 98.8 MB/s. Pi tus upload: 43-52 MB/s, above §6.1's
  31-37, but at 50-61 ms/MB of nginx CPU against §6.1's 45-47. That CPU
  criterion is **not met** (FastCDC plus per-chunk files and rows), and
  it is the open item.
- The HTTP/3 numbers are in §6.5.
- Not yet verified: a power cut with the drive root on HAMMER2 (h2dev's
  is UFS, drive.md §8.1).

Phase 3 status (2026-12-01): web UI, WASM worker and tests in
`docs/drive-ui.md`; Puppeteer desktop + phone 26/26 and the 1 GiB
reload/resume upload pass on h2dev; the manual phone checklist and a 1 GiB
run on the Pi LAN are still open.

Order rationale: the storage model (phase 1) decides everything after it,
and its crash safety is hardest to retrofit. The API comes before the UI
because the UI is its first client, and the CLI is the test harness. The
HTTP/3 spike is early and cheap, so the kernel work in phase 5 is decided
from numbers rather than assumed.

## 11. Open questions and risks

- **Chunk-file count and `fsync` rate on hammer2 RAID6:** small chunks
  mean many files and many fsyncs. Measure in phase 1 (1M chunk files,
  sustained upload with a sweeper running) before settling on chunk files
  over packs.
- **Lua streaming of multi-chunk downloads:** must stay near line rate
  (§5.3).
- **FastCDC in WASM vs C:** the browser and server chunkers must cut
  identically. Shared test vectors in the repo, run in CI, against both
  builds.
- **Browser QUIC with a private CA,** and whether phones prefer h3 on the
  LAN (§6.2).
- **iOS background uploads:** not possible from the web, so a native app,
  or WebDAV through a third-party app, may be needed for photo backup.
- **Thumbnail trust:** thumbnails come from the uploader, so a shared
  file's thumbnail can be wrong if the uploader lies. Accepted, and noted
  for shared folders.
- **SQLite write concurrency:** one writer at a time. With 50 users and
  chunk-level commits only at `finish`, this should be fine. Measure the
  journal and refcount transactions under the phase 2 load test.
