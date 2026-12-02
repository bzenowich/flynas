# FlyNAS Drive API, `/drive/v1` (contract)

Status: contract v1, 2026-12-01. The single source of truth for the web UI
(`overlay/usr/local/flynas/static/drive/`), the CLI (`tools/drive/flydrive.py`)
and the server (`lua/drive/*`). It refines `storage-design.md` §4-§5; where
the two differ, this file wins (differences are listed in §13). Change
requests from the UI side go in `docs/drive-api-requests.md`; only the
backend owner edits this file.

Contents: 1 conventions, 2 auth, 3 entries, 4 metadata, 5 change feed,
6 upload, 7 download, 8 thumbnails, 9 chunking and manifests (protocol),
10 trash, versions, search, usage, 11 limits, 12 status codes and error
tags, 13 differences from storage-design.md.

Changes:

- 2026-12-01 (implementation, pinned by `tools/drive/test_api.py`):
  path syntax errors (relative, empty component, trailing or double
  slash) are `400 bad_request`; bad name *contents* stay `invalid_name`
  (§1). A malformed id (not `n:<digits>`) is `400 bad_request`; a
  well-formed unknown one `404 not_found` (§1). `tokens/create` with
  `expires` in the past → `400 bad_request` (§2.2). A chunk the caller
  sent in a chunk PUT counts as held from then on, even if that upload
  is cancelled (§6.1 `need`). URLs may be up to 32 KiB, enough for
  `download_zip` with 1000 ids (§7.3).
- 2026-12-02: `503 unavailable` also when the store stays write-locked
  past its 5 s busy timeout (§12); clients already retry 503.

## 1. Conventions

- Base URL: `https://<nas>/drive/v1`. Same origin as the FlyNAS admin UI;
  no CORS.
- **Metadata calls** are `POST` with a JSON body (`Content-Type:
  application/json`, UTF-8) and return JSON. An empty body means `{}`.
- **Content calls** (`files/content`, `upload/.../chunk`, `chunks/`,
  `thumbnail`, `download_zip`) carry raw bytes; their parameters are in the
  URL query string (percent-encoded UTF-8, `encodeURIComponent`).
- **Success** is `200` with the JSON result unless stated otherwise.
  **Errors** are a non-2xx status with
  `{"error": {"tag": "not_found", "message": "human text", ...extra}}`.
  Code against `tag` (stable, §12), never `message`.
- **Addressing:** wherever a call takes a file or folder, it accepts either
  `"path"` or `"id"` (exactly one; both → `400 bad_request`).
  - `path`: absolute within the caller's drive, `/` separated, starting
    with `/`; `"/"` is the root. No trailing slash, no empty, `.` or `..`
    components. Matching is byte-exact and case-sensitive (clients should
    send NFC; the server stores names as given).
  - `id`: an opaque string (today `"n:<decimal>"`); stable across renames
    and moves, never reused. A malformed id → `400 bad_request`, an
    unknown one → `404 not_found`. The root's id is returned by `get_metadata
    {"path": "/"}`.
- **Names:** 1-255 bytes of valid UTF-8, no `/`, no NUL, no control
  characters (< 0x20, 0x7f), not `.` or `..`, no leading or trailing spaces.
  Violations → `400 invalid_name`.
- **rev:** opaque version id (today `"r:<decimal>"`), changes on every
  content change of a file (upload, restore). Folders have no rev.
- **Hashes:** BLAKE3-256 as 64 lowercase hex digits. Upper case → `400
  bad_request`.
- **Times:** integers, Unix milliseconds UTC (`mtime` is client-supplied,
  e.g. `File.lastModified`; `server_modified` is the server's clock).
- **Sizes:** integers, bytes (JSON numbers; exact up to 2^53).
- **Booleans** default to `false` when omitted; optional fields may be
  omitted or `null`.
- Unknown request fields are ignored (forward compatibility); clients must
  ignore unknown response fields.

## 2. Authentication

Two ways in. Every endpoint needs one; none is anonymous in v1 (public
links come in phase 4 under `/drive/v1/sharing` and `/s/<token>`).

### 2.1 Web UI: session cookie + CSRF header

- The FlyNAS session cookie `flynas_session` (HttpOnly, Secure,
  SameSite=Lax), obtained through the existing FlyNAS login:
  `POST /api/login {"username"}` → `{"auth_method": "totp"|"email",
  "login_token"}`, then `POST /api/login/verify {"login_token", "code"}`
  sets the cookie. `POST /api/logout` ends it. These are FlyNAS endpoints,
  not part of `/drive/v1`; the Drive UI may call them directly or send the
  user to `/` to log in.
- `GET /drive/v1/session` → `{"user": {"id": 1, "username": "alice",
  "is_admin": false}, "csrf": "<token>"}`. `401 unauthorized` when not
  logged in.
- **Every non-GET/HEAD request authenticated by the cookie must carry
  `X-CSRF-Token: <csrf>`**, else `403 csrf`. The token is bound to the
  session (it stays valid for the session's lifetime; fetch it once at
  startup and again after a `403 csrf`).
- GET/HEAD calls (downloads, thumbnails, chunks, zip, longpoll) need no
  CSRF header, so `<img src>`, `<video src>` and `<a download>` work
  with the cookie alone. No GET has side effects.

### 2.2 Everything else: Bearer tokens

- `Authorization: Bearer <token>` on any endpoint; no CSRF header needed.
  A request with an `Authorization` header is judged by it alone (the
  cookie is ignored).
- Personal access tokens, managed with a session (the UI's settings page)
  or with a token that has the `tokens` scope:
  - `POST /drive/v1/tokens/create {"name": "laptop", "scopes":
    ["files.read", "files.write"], "expires": null | ms}` →
    `{"id": "t:3", "token": "fdt_<43 base64url chars>", "name", "scopes",
    "created", "expires", "last_used": null}`. The token string is shown
    only here; the server stores only its hash.
  - `POST /drive/v1/tokens/list {}` → `{"tokens": [ {id, name, scopes,
    created, expires, last_used} ]}`.
  - `POST /drive/v1/tokens/revoke {"id": "t:3"}` → `{}`.
- Scopes: `files.read` (list, metadata, download, search, longpoll,
  usage), `files.write` (everything that changes files; implies nothing
  else), `tokens` (token management). Session auth has all scopes. A
  missing scope → `403 scope`.
- Later: OAuth2 authorization code + PKCE through the FlyNAS OIDC code,
  issuing the same kind of token.

## 3. Entries

The JSON shape of a file or folder, returned by every metadata call:

```json
{"tag": "file", "id": "n:42", "parent_id": "n:7", "name": "beach.jpg",
 "path": "/Photos/2026/beach.jpg", "size": 3145728,
 "content_hash": "<64 hex>", "rev": "r:99", "mtime": 1764583200000,
 "server_modified": 1764583260123, "mime": "image/jpeg",
 "thumbnails": [256, 2048]}

{"tag": "folder", "id": "n:7", "parent_id": "n:1", "name": "2026",
 "path": "/Photos/2026", "server_modified": 1764583260123}

{"tag": "deleted", "id": "n:42", "parent_id": "n:7", "name": "beach.jpg",
 "path": "/Photos/2026/beach.jpg", "deleted_at": 1764583999000}
```

- `content_hash`: the manifest hash (§9.3); equal content gives an equal
  value on every client. Use it as a cache key and to skip uploads.
- `mime`: the server's guess from the name's extension
  (`application/octet-stream` when unknown); the same value the download
  sends as `Content-Type`.
- `thumbnails`: the thumbnail sizes stored for this content (§8), `[]` if
  none.
- `path` is the current path. The root folder has `"name": ""`, `"path":
  "/"` and `"parent_id": null`.
- `deleted` entries appear only in the change feed (§5), `list_trash`
  (§10.1), and results of `delete`.
- Trash entries (§10.1) are file or folder entries with extra
  `"deleted_at"` and `"original_path"` fields.

## 4. Metadata calls

All `POST`, all need `files.read` (reads) or `files.write` (writes).

| Endpoint | Request | Result |
|---|---|---|
| `files/get_metadata` | `{path\|id}` | entry |
| `files/list` | `{path\|id, recursive, limit}` | `{entries, cursor, has_more}` |
| `files/list/continue` | `{cursor, limit}` | `{entries, cursor, has_more}` |
| `files/list/get_latest_cursor` | `{path\|id, recursive}` | `{cursor}` |
| `files/create_folder` | `{path, parents, autorename}` | entry |
| `files/move` | `{from_path\|from_id, to_path, autorename, if_rev}` | entry |
| `files/copy` | `{from_path\|from_id, to_path, autorename}` | entry |
| `files/delete` | `{path\|id, if_rev}` | deleted entry |
| `files/move_batch`, `files/copy_batch` | `{entries: [<move/copy request>, ...]}` | `{entries: [result, ...]}` |
| `files/delete_batch` | `{entries: [<delete request>, ...]}` | `{entries: [result, ...]}` |

Details:

- **`files/list`** lists one folder (`recursive: false`) or a whole subtree
  (`recursive: true`, parents before children). `limit`: default 500, max
  2000. Order: folders first, then by name (byte order); recursive
  listings are in no particular order beyond parents-before-children.
  When `has_more` is true, call `list/continue` with the cursor. When
  false, the cursor is a change cursor for that folder (§5). Listing a
  file → `409 not_a_folder`.
- **`create_folder`**: `parents: true` creates missing ancestors (like
  `mkdir -p`) and then succeeds on an existing folder too (returns it).
  Without it a missing parent → `404 not_found` and an existing name →
  `409 conflict` (or a renamed folder with `autorename`).
- **`autorename`** (create, move, copy, upload): on a name clash, use
  `"name (1).ext"`, `"name (2).ext"`, ... instead of failing with `409
  conflict`. The extension is the part after the last dot, unless the dot
  is the first character.
- **`move`** renames and/or moves; it never changes content or rev.
  `to_path` is the full new path (parent must exist and be a folder, else
  `404 not_found` / `409 not_a_folder`). Moving a folder into itself or a
  descendant → `400 cycle`. Moving onto the same path is a no-op success.
  `if_rev` (files only): fail with `409 rev_mismatch` unless the file's
  current rev equals it.
- **`copy`** creates new nodes pointing at the same content (no data
  copied); a folder copy copies the subtree (current versions only, not
  history). Copies get new ids and revs; `content_hash` is equal.
- **`delete`** moves the file or folder (with its subtree) to the trash
  (§10.1) and returns its `deleted` entry. Deleting the root → `400
  bad_request`.
- **Batch calls** run the items in order, each independently (one failure
  does not stop or roll back the others), max 1000 items. Each result is
  `{"tag": "ok", "entry": {...}}` or `{"tag": "error", "error": {"tag",
  "message"}}`, in request order. The HTTP status is 200 if the batch
  itself was valid.

## 5. Change feed and long-poll

- A **cursor** is an opaque string naming a scope (a folder, recursive or
  not) and a position in the server's change journal. It comes from the
  last page of `files/list`, from `list/get_latest_cursor`, or from
  `list/continue`.
- `files/list/continue {cursor}` with a change cursor returns what changed
  in the scope since that position: for each changed node, its **current**
  state (a file/folder entry, or a `deleted` entry when it was trashed,
  purged, or moved out of the scope; a node moved into the scope appears
  as a normal entry). At most one entry per node per response, in journal
  order. `has_more: true` → call again at once; `has_more: false` → caught
  up; keep the returned cursor.
- Deleting a folder reports the folder as `deleted`; its descendants are
  implied (they are not listed one by one).
- If the journal no longer reaches back to the cursor (retention: at least
  30 days) or the scope folder was deleted, `409 cursor_reset`: start over
  with `files/list`.
- **`GET /drive/v1/changes/longpoll?cursor=<c>&timeout=<s>`** (`timeout`
  30-300, default 60) blocks until something in the cursor's scope
  changes or the timeout passes, then returns `{"changes": true|false}`,
  plus `"backoff": <seconds>` when the client must wait that long before
  the next longpoll. It does not advance the cursor: after `changes:
  true`, call `list/continue`. Needs `files.read`.
- The web UI may use longpoll on the folder it shows (cursor from its
  `files/list`) to refresh live; it should keep at most one longpoll open
  per tab.

## 6. Upload

### 6.1 Negotiated upload (any size, deduplicated, resumable)

```
1. POST /drive/v1/upload/start        files + chunk lists -> upload_id, need
2. PUT  /drive/v1/upload/<upload_id>/chunk/<hash>     each needed chunk
3. POST /drive/v1/upload/<upload_id>/finish            -> entries
```

The client chunks and hashes each file first (§9; the browser does this in
a Web Worker with the WASM build).

**1. `POST upload/start`** (`files.write`)

```json
{"files": [
  {"path": "/Photos/2026/beach.jpg", "size": 3145728, "mtime": 1764583200000,
   "chunks": [["<64 hex>", 1060422], ["<64 hex>", 2085306]],
   "content_hash": "<64 hex>",
   "mode": "add", "if_rev": null, "autorename": true}
]}
```

- `files`: 1-1000 files; total chunks over all files ≤ 100,000; body ≤ 8
  MiB.
- `chunks`: `[hash, length]` in file order. Each length 1..4194304; the
  lengths must sum to `size` (else `400 bad_manifest`). An empty file has
  `"chunks": []`. The server does not check that the boundaries are
  FastCDC's (§9); other boundaries work but dedup worse.
- `content_hash` (optional): the client's manifest hash; if given and it
  does not match the chunk list → `400 bad_manifest`.
- `mode`:
  - `add` (default): create a new file. If the name exists: autorename,
    or `409 conflict`.
  - `overwrite`: create, or replace the content of the existing file at
    `path` (a new version; the old one goes to the version history).
  - `update`: replace the existing file only if its current rev equals
    `if_rev`. If it differs: with `autorename`, the upload is saved next to
    it as `"name (conflicted copy YYYY-MM-DD).ext"`; without, `409
    rev_mismatch`.
- Missing parent folders are created (like `create_folder parents:true`).
  A path whose parent is a file → `409 not_a_folder`.
- Per-file problems detectable now (invalid name, conflict, not a folder,
  rev mismatch) do **not** fail the request: that file gets an error and
  is left out of the upload (see `files[].error` below). Malformed JSON or
  limits exceeded fail the whole request.
- Quota: if the total `size` of the accepted files exceeds the free quota
  → `507 quota_exceeded` for the whole request.

Result:

```json
{"upload_id": "u_9f2c...", "expires": 1764669600000,
 "files": [{"index": 0, "status": "ok"},
           {"index": 1, "status": "error", "error": {"tag": "conflict", "message": "..."}}],
 "need": ["<64 hex>", "..."]}
```

- `need`: the distinct chunk hashes the client must send, over all
  accepted files, in first-use order. A chunk is left out only if the
  caller already provably holds it (it is in a file they can read, or they
  sent its bytes in an earlier chunk PUT, even one of a cancelled upload;
  storage-design.md §4.3). An empty `need` means
  `finish` can be called at once (re-upload of known content costs no
  transfer).
- The session pins its chunks until it finishes or expires. `expires` is
  24 h after the last request touching the session (each chunk PUT
  extends it).

**2. `PUT upload/<upload_id>/chunk/<hash>`** (`files.write`)

- Body: the chunk's bytes (`Content-Type: application/octet-stream`,
  `Content-Length` required, ≤ 4194304).
- The server hashes the body (BLAKE3) and checks the length against the
  manifest. Success is always **`204 No Content`**, whether the bytes were
  written or the store already had the chunk (one answer, so an upload
  cannot probe what other users store).
- Idempotent: re-sending a chunk is a `204`. Send in any order, several in
  parallel (4-8 at a time is right for GbE), and retry each one
  individually on a network error or `5xx`.
- Errors: `422 hash_mismatch` (body's BLAKE3 ≠ `<hash>`), `422
  length_mismatch` (body length ≠ the manifest's length for that hash),
  `400 chunk_not_in_upload`, `404 upload_not_found` (unknown, finished,
  cancelled, or expired), `413 too_large`, `507 quota_exceeded` (disk
  full).

**3. `POST upload/<upload_id>/finish`** (`files.write`)

- Body: `{}` to commit every accepted file, or `{"indexes": [0, 3]}` to
  commit only those (a large batch can commit files as their chunks
  complete). Each file is committed at most once.
- Result: `{"files": [{"index": 0, "tag": "ok", "entry": {...}},
  {"index": 3, "tag": "error", "error": {"tag": "missing_chunks",
  "message": "...", "missing": ["<hex>", ...]}}]}`, status 200. Per-file
  errors: `missing_chunks`, `conflict` (the name was taken since start and
  no autorename), `rev_mismatch`, `quota_exceeded`.
- The upload session ends when every accepted file has been committed (or
  on cancel/expiry); a later request on it → `404 upload_not_found`.

**Other upload calls**

- `GET /drive/v1/upload/<upload_id>` → `{"upload_id", "expires", "files":
  [{"index", "path", "size", "status": "pending"|"done"|"error"}], "need":
  [<hashes still missing>]}`: resume after a reload (the UI keeps the
  `upload_id` and the manifests in IndexedDB).
- `POST /drive/v1/upload/<upload_id>/cancel {}` → `{}`: unpins the chunks
  and drops the session.

### 6.2 Single-request upload (small files)

`PUT /drive/v1/files/content?path=<path>&mode=add|overwrite|update&if_rev=<rev>&autorename=1&mtime=<ms>`

- Body ≤ 4194304 bytes. The server chunks and hashes it itself and stores
  it like a negotiated upload (dedup on storage, not on bandwidth). Query
  parameters mean the same as in `upload/start`; booleans are `1`/`0`.
- Optional header `Drive-Content-Hash: <manifest hash>`: verified, `422
  hash_mismatch` on a mismatch.
- Result: `200` with the entry. Errors as for `upload/start` and
  `finish`, plus `413 too_large` for bigger bodies (use §6.1).
- Use it for files of at most one chunk's worth (≤ 256 KiB always is one
  chunk), where negotiating costs more than sending.

### 6.3 tus (compatibility)

`/drive/api/tus` (docs/drive.md §1) stays for simple clients and tus
libraries; uploads are chunked server-side into the same store and appear
as normal files. New clients should use §6.1.

## 7. Download

### 7.1 File content

`GET /drive/v1/files/content?id=<id>|path=<path>[&rev=<rev>][&dl=1]`
(`files.read`; also `HEAD`)

- `rev` picks an old version (§10.2); default is the current one.
- **Range:** a single range (`bytes=a-b`, `bytes=a-`, `bytes=-n`) →
  `206` with `Content-Range`; unsatisfiable → `416` with
  `Content-Range: bytes */<size>`. Multi-range requests are answered with
  the whole body (`200`). `If-Range` (ETag form) is honoured.
- Response headers: `Content-Type` (the entry's `mime`), `Content-Length`,
  `Accept-Ranges: bytes`, `ETag: "<content_hash>"`, `Last-Modified` (the
  version's `server_modified`), `Drive-Content-Hash`, `Drive-Rev`,
  `Content-Disposition: inline` (or `attachment` with `dl=1`) with
  `filename*=UTF-8''<name>`.
- `If-None-Match: "<content_hash>"` → `304`.
- Caching: `Cache-Control: private, no-cache` without `rev`; with `rev`
  (immutable content) `private, max-age=31536000, immutable`.
- Safety: every content response carries `X-Content-Type-Options: nosniff`
  and `Content-Security-Policy: sandbox; default-src 'none'; img-src
  'self' data:; media-src 'self'; style-src 'unsafe-inline'`, so a stored
  HTML or SVG file opened directly cannot run script in the FlyNAS
  origin. Previews in `<img>`, `<video>`, `<audio>` and the UI's own text
  viewer (fetch + render as text) are unaffected; PDFs should be rendered
  with pdf.js from a `fetch`ed blob, not by navigating an iframe to the
  URL.

### 7.2 Manifest and chunks

- `POST /drive/v1/files/get_manifest {path|id, rev}` → `{"size",
  "content_hash", "rev", "chunks": [[hash, length], ...]}` (`files.read`).
- `GET /drive/v1/chunks/<hash>` → the chunk's bytes (`files.read`),
  `Content-Type: application/octet-stream`, `Cache-Control: private,
  max-age=31536000, immutable`, `ETag: "<hash>"`. Only for chunks of files
  the caller can read (any version, including trash); otherwise `404
  not_found` (never 403: no existence oracle). No Range.

A client that already has some chunks (a sync client, the browser cache)
fetches the manifest and then only the chunks it lacks.

### 7.3 Folder or selection as zip

`GET /drive/v1/files/download_zip?id=<id>[&id=<id>...][&name=<zip name>]`
(`files.read`; GET so that a plain link or `<a download>` works)

- One `id`: that folder's contents, zip named `<folder>.zip`. Several
  `id`s (files and/or folders, up to 1000): those items at the zip's top
  level, named `name` (default `download.zip`).
- Stored (no compression), ZIP64 where needed, UTF-8 names (flag bit 11),
  data descriptors (CRC-32 computed while streaming), empty folders as
  directory entries. Size unknown up front: no `Content-Length`, no Range.
- Errors before the first byte are normal JSON errors; a failure after
  streaming started truncates the zip (the client sees a broken archive).
- At most 100,000 files per zip (`413 too_large`).

## 8. Thumbnails (side objects)

Thumbnails are made by the uploading client (canvas, `createImageBitmap`,
a `<video>` frame) and stored as small side objects attached to a file's
**content** within the owner's drive: every file and version in that drive
with the same `content_hash` shares them (copies, restores, re-uploads).

- Sizes: `256` (grid and list: longest side ≤ 256 px, ≤ 64 KiB) and `2048`
  (full-screen preview for formats the browser cannot show, such as HEIC
  or RAW: longest side ≤ 2048 px, ≤ 1 MiB). Others → `400 bad_request`.
- Formats: `image/webp` (preferred), `image/jpeg`, `image/png`, given as
  `Content-Type`.
- **Upload:** `PUT /drive/v1/files/thumbnail?id=<id>&rev=<rev>&size=256`
  (`files.write`), body = the image → `204`. `rev` must be a version of
  that file (`404 not_found` otherwise). Replaces an existing one. Errors:
  `413 too_large`, `415 unsupported_media_type`.
- **Fetch:** `GET /drive/v1/files/thumbnail?id=<id>[&rev=<rev>]&size=256`
  (`files.read`) → the image with its stored `Content-Type`, or `404
  not_found`. With `rev`: `Cache-Control: private, max-age=31536000,
  immutable`; without: `private, no-cache` with `ETag`. The entry's
  `thumbnails` field says which sizes exist, so the UI requests only
  those.
- Thumbnails are not counted against the quota and are deleted with the
  last version of their content.
- Trust: a thumbnail shows what its uploader sent (storage-design.md §11).

## 9. Chunking and manifests (protocol)

Everything in this section is protocol: every client and the server must
produce identical results for identical bytes, or dedup breaks. Changing
any of it means a new protocol version.

### 9.1 Parameters

| Name | Value |
|---|---|
| MIN | 262144 (256 KiB) |
| AVG | 1048576 (1 MiB) |
| MAX | 4194304 (4 MiB) |
| MASK_S (below AVG) | `0xFFFFFC0000000000` (top 22 bits) |
| MASK_L (from AVG) | `0xFFFFC00000000000` (top 18 bits) |
| Gear table | 256 × uint64, `overlay/usr/local/flynas/src/fastcdc/fastcdc_gear.h` |
| Chunk id | BLAKE3-256 (default hash mode, 32-byte output) of the chunk's bytes |

Normalization level 2: the mask has log2(AVG) + 2 = 22 bits before AVG and
log2(AVG) - 2 = 18 bits after. The masks are the top bits because the gear
hash shifts left: the top bit depends on the last 64 bytes, the low bits
only on the last few.

**Gear table:** `gear[i]` is the little-endian uint64 at bytes 8i..8i+7 of
the first 2048 bytes of BLAKE3 extended output (plain hash mode) over the
34 ASCII bytes `FlyNAS Drive FastCDC gear table v1`.
`src/fastcdc/gen_gear.c` regenerates the committed table; `gear[0] =
0x1a8da255a78ff22e`, `gear[255] = 0xd654e84bf378c1cc`.

### 9.2 Cut-point algorithm

One chunk at a time, from the start of the remaining data `d` of length
`n` (all arithmetic on `fp` mod 2^64):

```
cut(d, n):
    if n <= MIN: return n               # last chunk (also: files <= 256 KiB are one chunk)
    end    = min(n, MAX)
    normal = min(AVG, end)
    fp = 0
    i  = MIN                            # bytes 0..MIN-1 are not hashed
    while i < normal:
        fp = (fp << 1) + gear[d[i]];  i += 1
        if fp & MASK_S == 0: return i
    while i < end:
        fp = (fp << 1) + gear[d[i]];  i += 1
        if fp & MASK_L == 0: return i
    return end
```

The file is cut repeatedly: chunk 1 is `d[0:cut(d, n)]`, the rest is cut
again from its own start with `fp` reset to 0. An empty file has no
chunks. Equivalently, per byte at index `j` of the current chunk: `j <
MIN` is skipped; `MIN ≤ j < AVG` hashes and tests `MASK_S`; `AVG ≤ j < MAX`
tests `MASK_L`; after the byte at `j = MAX-1` the chunk ends regardless;
end of input ends the last chunk. That per-byte form is what the
streaming C code implements; `tools/drive/vectors/ref_cdc.py` implements
the form above, and both agree on the vectors.

### 9.3 Manifest and content hash

- The **packed manifest** of a file is, for each chunk in file order, its
  32 raw BLAKE3 bytes followed by its length as a 4-byte little-endian
  unsigned integer: 36 bytes per chunk, no header, no padding.
- **`content_hash`** = BLAKE3-256 of the packed manifest. For an empty
  file (no chunks) it is BLAKE3 of zero bytes,
  `af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262`.
- A whole-file BLAKE3 is not part of the protocol (the vectors include it
  only as a check of the hasher).

### 9.4 Implementations and test vectors

- C: `overlay/usr/local/flynas/src/fastcdc/` (`fastcdc.h`: streaming
  `fastcdc_init` / `fastcdc_update` / `fastcdc_finish`; freestanding, no
  libc). `build.sh` makes `libfastcdc.so` (h2dev: `bin/deploy` rebuilds
  it into `/usr/local/lib`; Pi: `ONLY=fastcdc bin/arm-flynas-runtime`).
  WASM: `clang --target=wasm32 -O2 -nostdlib -c fastcdc.c` and link with
  BLAKE3 (the UI's build script).
- LuaJIT: `lua/drive/chunker.lua` (FFI) and `drive/fsio.lua`
  `blake3_hex`.
- Vectors: `tools/drive/vectors/vectors.txt`, generated from `spec.txt`.
  Each vector's input is a list of segments: `prng SEED SKIP LEN` = bytes
  [SKIP, SKIP+LEN) of the **xorshift32** stream from SEED (uint32 state
  `x = SEED`; per step `x ^= x << 13; x ^= x >> 17; x ^= x << 5`, then
  emit `x` as 4 bytes little-endian; the first emitted word is the first
  step's result), and `fill BYTE LEN`. Expected values: `size`, `chunk
  OFFSET LENGTH HASH` lines, `manifest` (content_hash) and `file` (whole-
  input BLAKE3). In JS: `x ^= x << 13; x ^= x >>> 17; x ^= x << 5; x >>>=
  0`, written with a `DataView.setUint32(o, x, true)`.
- Checkers: `tools/drive/vectors/run.sh` (C on the host, feeding each input
  whole, byte by byte, and in several split sizes, plus the Python
  reference), `run-ffi.sh` (LuaJIT FFI on h2dev). The WASM build must pass
  the same file (the UI's test).
- Vectors cover: empty, 1 byte, 100 KiB, exactly MIN, MIN+1, exactly AVG,
  exactly MAX, 5 MB odd size, 9 MiB of zeros (MAX cuts), 20 MiB random,
  the same 20 MiB with 1000 bytes inserted at 10 MiB (16 of 17 chunks
  shared), and a mixed constant/random input.

## 10. Trash, versions, search, usage

### 10.1 Trash

- `files/delete` moves to the trash; trashed items keep their ids.
  `POST files/list_trash {limit, cursor}` → `{"entries": [trash entries,
  newest first], "cursor", "has_more"}` (top-level trashed items only: a
  trashed folder lists as one entry). Trash entries are file/folder
  entries plus `deleted_at` and `original_path`.
- `POST files/restore {id, to_path}` → entry. Restores a trashed item (with
  its subtree) to `original_path`, or to `to_path` if given; missing
  parents are recreated; on a name clash it is autorenamed.
- `POST files/purge {id}` → `{}`: permanently deletes a trashed item and
  its versions (refused with `409 retention` when deletion protection
  applies, phase 6). `POST files/empty_trash {}` → `{"purged": <count>}`.
- Items are purged automatically `trash_days` after `deleted_at` (default
  30, an admin setting).

### 10.2 Versions

- `POST files/list_revisions {path|id, limit}` (default 100, max 1000) →
  `{"is_deleted": bool, "entries": [{"rev", "size", "content_hash",
  "mtime", "server_modified", "author": "alice"}, ...]}`, newest first; the
  first is the current version (unless the file is in the trash).
- `POST files/restore_revision {path|id, rev}` → entry. Makes that
  version's content current as a **new** version (new rev; history is
  never rewritten).
- Old versions download with `files/content?id=..&rev=..` (§7.1).
- Retention (default, until phase 6 policies): keep every version 30 days,
  then thin to at most 100 per file. Old versions count against the quota.

### 10.3 Search

`POST files/search {query, path, kind, limit}` → `{"entries": [...],
"has_more": bool}` (`files.read`).

- Matches names (SQLite FTS5): each whitespace-separated word of `query`
  must prefix-match a word of the name (FTS5 `unicode61` tokenizer with
  diacritics removed: case-insensitive, words split on
  non-alphanumerics, so `beach 2026` finds `Beach-2026-07.jpg`). Max 100
  characters.
- `path` limits to a subtree (default `/`), `kind`: `file` | `folder` |
  omitted for both; `limit` default 100, max 1000. Trashed items are not
  returned. Order: best match first.

### 10.4 Quota and usage

`POST users/get_space_usage {}` → `{"used": 123, "quota": 1073741824 |
null, "current": 100, "versions": 20, "trash": 3}` (bytes; `files.read`).

- `used = current + versions + trash`: logical bytes of the caller's
  current files, old versions and trashed items, where identical content
  (same `content_hash`) is counted once per drive. Dedup against other
  users does not lower it. `quota: null` means unlimited (the default;
  set by an admin in the FlyNAS UI).
- Uploads that would exceed the quota fail with `507 quota_exceeded`
  (§6). Emptying the trash frees quota.

## 11. Limits

| Limit | Value | Error |
|---|---|---|
| Chunk size | 1..4194304 bytes | `413 too_large` / `400 bad_manifest` |
| Files per `upload/start` | 1000 | `413 too_many_files` |
| Chunks per `upload/start` (all files) | 100,000 | `413 too_many_chunks` |
| `upload/start` body | 8 MiB | `413 too_large` |
| Other JSON request bodies | 1 MiB | `413 too_large` |
| Single-request upload body | 4194304 bytes | `413 too_large` |
| Upload session idle expiry | 24 h | `404 upload_not_found` |
| Batch items | 1000 | `413 too_many_entries` |
| `list` / `list/continue` limit | default 500, max 2000 | clamped |
| Zip | 1000 ids, 100,000 files | `413 too_large` |
| Name | 1-255 bytes | `400 invalid_name` |
| Path depth | 64 components | `400 invalid_name` |
| Thumbnails | 256: ≤ 64 KiB, 2048: ≤ 1 MiB | `413 too_large` |
| Longpoll timeout | 30-300 s | clamped |

A single file is limited only by the 100,000-chunk list: at least 25 GiB
(every chunk at MIN), about 100 GiB for typical data. Larger files need a
protocol extension (appending chunk lists), not planned for v1.

## 12. Status codes and error tags

| Status | Tags |
|---|---|
| 200 | success with a JSON body (also batch results with per-item errors) |
| 204 | success, no body (chunk PUT, thumbnail PUT) |
| 206 | partial content (Range) |
| 304 | not modified (`If-None-Match`) |
| 400 | `bad_request` (malformed JSON, wrong types, both/neither path and id), `invalid_name`, `bad_manifest`, `chunk_not_in_upload`, `cycle` |
| 401 | `unauthorized` (no or expired session/token) |
| 403 | `csrf` (missing/wrong `X-CSRF-Token`), `scope` (token lacks the scope), `forbidden` (not allowed, e.g. another user's file once sharing exists) |
| 404 | `not_found` (no such path/id/rev/chunk/thumbnail, or not visible to the caller), `upload_not_found` |
| 405 | `method_not_allowed` |
| 409 | `conflict` (name exists), `rev_mismatch` (`if_rev`), `not_a_folder`, `is_a_folder` (content call on a folder), `cursor_reset`, `retention` (phase 6) |
| 413 | `too_large`, `too_many_files`, `too_many_chunks`, `too_many_entries` |
| 415 | `unsupported_media_type` (thumbnail format) |
| 416 | range not satisfiable (no JSON body) |
| 422 | `hash_mismatch`, `length_mismatch` |
| 429 | `rate_limited` (with `Retry-After`) |
| 500 | `internal` |
| 503 | `unavailable` (drive store not mounted / maintenance / busy; with `Retry-After`) |
| 507 | `quota_exceeded` (user quota or disk full) |

Retry rules for clients: retry `429`, `503` (after `Retry-After`), other
`5xx` and network errors with exponential backoff; chunk PUTs and all
read calls are idempotent; `upload/start` is safe to repeat (it makes a
new session); `finish` is safe to repeat (already committed files come
back as `ok` with their entry).

## 13. Differences from storage-design.md §5

- Chunk PUT always answers `204` (storage-design said `201` stored /
  `200` already had it): distinguishing them would be an existence
  oracle, against §4.3 rule 2.
- `upload/start` always takes a `files` array and returns `need` as a list
  of distinct **hashes** (not indexes), so one chunk shared by several
  files is sent once. Per-file errors do not fail the batch; `finish`
  can commit a subset (`indexes`).
- New: `GET upload/<id>` (resume), `upload/<id>/cancel`,
  `files/get_manifest`, `files/list/get_latest_cursor`, `files/list_trash`,
  `files/purge`, `files/empty_trash`, `users/get_space_usage`,
  `files/thumbnail`, `/drive/v1/session` (CSRF token), `tokens/*`.
- `download_zip` is a `GET` with ids in the query (a POST cannot carry
  the CSRF header from a plain download link).
- Times are integer milliseconds; ids and revs are opaque strings.
- The single-request upload is limited to 4 MiB and chunked by the
  server (it may produce several chunks); it is not limited to one chunk.
- Content responses are sandboxed with CSP (§7.1).
