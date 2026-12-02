# Drive web UI (phase 3)

The browser client for `/drive/v1` (contract: `docs/drive-api.md`,
design: `storage-design.md` §7). Plain HTML, CSS and ES modules under
`overlay/usr/local/flynas/static/drive/`, served as static files by the
`location /` block; no bundler, no framework, no build step except the
WASM chunker. The admin UI links to it ("Drive" in the sidebar).

## Layout

| File | What |
|---|---|
| `index.html`, `app.css` | shell; desktop grid of sidebar / list / details, phone layout ≤ 720 px |
| `js/app.js` | state, hash routing (`#/path`, `#trash`, `#search?q=`), list/grid, selection, keyboard, drag-drop, dialogs, details pane, viewer, longpoll refresh, quota, share-target intake |
| `js/api.js` | fetch wrapper: CSRF token from `session` (refetched after a `403 csrf`), retries with backoff on `429`/`5xx`/network, `ApiError(tag)` |
| `js/upload.js` | upload queue (below) |
| `js/chunk-worker.js` | module Web Worker: streams a `File` in 4 MiB slices through the WASM chunker |
| `js/chunker.js`, `chunker.wasm` | FastCDC + BLAKE3 (the server's C sources, `ui/build-drive-wasm.sh`) |
| `js/idb.js` | IndexedDB `flynas-drive`: `queue` (upload items incl. the `File`), `share` (share-target hand-off) |
| `js/thumbs.js` | client thumbnails (§5.4 of the contract) |
| `js/preview.js`, `js/md.js` | previews; a small markdown renderer that escapes first |
| `vendor/pdfjs-4.10.38/` | pdf.js legacy build, Apache-2.0, pinned (README has the tarball hash) |
| `sw.js`, `manifest.json`, icons | PWA: network-first shell cache, Web Share Target (`POST /drive/share-target`) |

## Upload queue

- Files ≤ 256 KiB go as one `PUT files/content` (no hashing).
- Larger files: hashed in 1–2 workers (FastCDC chunk list + content hash),
  then `upload/start` → `PUT chunk` for `need` only (6 in flight, 3 files
  at a time) → `finish`; `missing_chunks` on finish resends up to 3 rounds.
- Every state change is written to IndexedDB together with the `File`
  object. After a reload or a closed tab the queue is restored: an item
  with an `upload_id` asks `GET upload/<id>` for what is still needed and
  sends only that (a fresh `start` if the session expired); a browser that
  cannot store the `File` marks the item "pick the file again".
- Name clash in the shown folder: dialog Replace (new version, `mode:
  overwrite`) / Keep both (`autorename`).
- After `done`, image and video files get thumbnails: 256 px (and 2048 px
  for formats the browser decodes but cannot show natively), WebP, else
  JPEG, quality stepped down to fit the size limits; video poster from a
  frame at min(1 s, duration/10).

## Previews

Images and video/audio load straight from `files/content` (Range for
media); text/markdown/code fetch the first MiB with a Range request; PDF is
fetched as a blob and rendered by pdf.js (`isEvalSupported: false`, pages
rendered lazily) — never an iframe, the content responses carry the
sandbox CSP. Files without a preview show their thumbnail if one exists.

## Tests

| Test | What | Result |
|---|---|---|
| `tools/uitest/test-drive-wasm.mjs` | node: every vector whole + odd splits + byte-wise | 70/70 |
| `tools/uitest/test-drive-wasm-chrome.mjs` | headless Chrome, the real worker: vectors (selftest and streamed `Blob`), throughput | 60/60; 173-204 MB/s chunk + hash, 138-140 MB/s with the whole-file hash (host, 256 MiB, Chrome 158); the 1 GiB run hashed at 183 MB/s |
| `tools/uitest/test-drive-ui.mjs` | desktop 1280×800 + phone 390×844: login, create folder, upload (single + chunked, hashes checked), thumbnail, dedup re-upload (0 chunk PUTs), reload mid-upload → resume, previews (md, text, image, PDF, audio Range), rename/move/copy, versions + restore, trash + restore, search, keyboard, grid; phone layout, long-press, swipe viewer; admin-UI link | 25/25 on the mock, 26/26 on h2dev (2026-12-01) |
| `tools/uitest/test-drive-1g.mjs` | 1 GiB unique file uploaded through the UI, page reloaded at ~40 %, resumes from IndexedDB, committed hash checked | passes on h2dev: reload at 382 MiB, after it 573 MiB sent for the 642 MiB not yet acknowledged; 10-21 MB/s through slirp + ssh tunnel (not a LAN figure) |

Run against the mock: `node tools/drive-ui-mock/server.mjs --port 8099`
then `DRIVE_BASE=http://localhost:8099 MOCK=1 node test-drive-ui.mjs`
(login code `000000`; `--chunk-delay` / `POST /__mock/config` slow chunk
PUTs). Against h2dev the WASM and UI tests run from
`tools/uitest/run-all.sh`; the 1 GiB test is run by hand with the same
tunnel and `TOTP_SECRET`.

Not yet done: the 1 GiB run on the real LAN (browser on the host → Pi);
the Pi has no `/drive/v1` until the backend is deployed there.

Node/V8 for comparison: 326 MB/s chunk + hash, BLAKE3 alone 427 MB/s. The
WASM build is portable C (no SIMD128); a phone is expected to hash at
roughly a fifth of the host, still faster than its Wi-Fi uplink.

## Manual phone checklist (Android Chrome + iPhone Safari)

Not automatable here; run on real phones on the LAN against the Pi or
h2dev, accept the self-signed certificate first.

1. Open `https://<nas>/drive/`, log in with username + TOTP; the app
   fills the screen, no horizontal scrolling, the bottom bar is above the
   home indicator (iPhone) / gesture bar (Android).
2. Drawer: ☰ opens My Drive / Trash / quota; tapping the scrim closes it.
3. Browse: tap a folder opens it; breadcrumbs collapse on deep paths;
   back button / back gesture goes to the parent.
4. Long-press a file selects it (no system context menu, no text
   selection); taps add to the selection; bottom bar shows Download /
   Move / Rename / Trash; Select clears.
5. Upload from the bottom bar: pick several photos from the gallery and
   a video from the camera roll; progress shows; lock the screen for 30 s
   and unlock — the queue continues or resumes (iOS suspends background
   tabs: expect a resume, not continuous progress).
6. Kill the browser mid-upload of a large video and reopen `/drive/`: the
   item is restored and continues (or asks to pick the file again on a
   browser that cannot keep it — note which).
7. Thumbnails appear for the photos (including HEIC on iPhone — the 2048
   preview too).
8. Tap a photo: full-screen viewer; swipe left/right moves between files,
   swipe down closes; pinch-zoom works on images.
9. Video and audio play with seeking (Range); a PDF renders and scrolls;
   a `.md` file renders; a text file shows.
10. Rename, move to another folder, trash, restore from Trash.
11. Versions: re-upload a file with the same name → Replace; Versions
    lists two; restore the old one.
12. Search finds a file by a word of its name.
13. Install: Android "Add to Home screen"/"Install app", iPhone Share →
    Add to Home Screen; it opens standalone with the Drive icon.
14. Share target (Android, installed PWA only): share a photo from the
    gallery to "Drive" → the app opens with a dialog to choose the
    folder → it uploads. (iOS has no Web Share Target.)
15. Dark mode follows the system setting.

Status: not yet run on real phones.
