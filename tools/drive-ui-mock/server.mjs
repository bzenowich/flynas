// In-memory mock of the Drive API (docs/drive-api.md, contract v1) for
// developing and testing the web UI without the real server. Serves
// overlay/usr/local/flynas/static at / (so the UI is at /drive/), the
// FlyNAS login endpoints the UI uses, and /drive/v1/*. Plain HTTP on
// localhost (a secure context, so service workers work).
//
//   node tools/drive-ui-mock/server.mjs [--port 8099] [--chunk-delay MS] [--quota BYTES]
//
// Login: any username, code "000000". Chunks are verified with the same
// WASM BLAKE3 the UI uses. Test hooks (no auth): GET /__mock/stats returns
// counters (chunk bytes received, ...), POST /__mock/reset clears all state,
// POST /__mock/config {"chunkDelay": ms} changes the per-chunk delay.
import http from 'http';
import { readFileSync, statSync, createReadStream } from 'fs';
import { fileURLToPath } from 'url';
import { dirname, join, extname, normalize } from 'path';
import { randomBytes } from 'crypto';

const here = dirname(fileURLToPath(import.meta.url));
const STATIC = join(here, '../../overlay/usr/local/flynas/static');
const { Chunker } = await import(join(STATIC, 'drive/js/chunker.js'));
const wasm = readFileSync(join(STATIC, 'drive/chunker.wasm'));
const hasher = await Chunker.create(wasm);

const args = process.argv.slice(2);
const opt = (name, def) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : def; };
const PORT = +opt('--port', 8099);
const cfg = { chunkDelay: +opt('--chunk-delay', 0), quota: opt('--quota', null) === null ? null : +opt('--quota') };

const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css',
    '.json': 'application/json', '.wasm': 'application/wasm', '.svg': 'image/svg+xml',
    '.png': 'image/png', '.webmanifest': 'application/manifest+json', '.mjs': 'text/javascript',
    '.txt': 'text/plain', '.ico': 'image/x-icon' };
const FMIME = { jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', gif: 'image/gif', webp: 'image/webp',
    svg: 'image/svg+xml', heic: 'image/heic', mp4: 'video/mp4', webm: 'video/webm', mov: 'video/quicktime',
    mp3: 'audio/mpeg', ogg: 'audio/ogg', wav: 'audio/wav', m4a: 'audio/mp4', flac: 'audio/flac',
    pdf: 'application/pdf', txt: 'text/plain', md: 'text/markdown', json: 'application/json',
    js: 'text/javascript', css: 'text/css', html: 'text/html', c: 'text/x-c', h: 'text/x-c',
    lua: 'text/x-lua', py: 'text/x-python', sh: 'text/x-shellscript', csv: 'text/csv', zip: 'application/zip' };
const mimeOf = (name) => FMIME[(name.match(/\.([^.]+)$/) || [])[1]?.toLowerCase()] || 'application/octet-stream';

// ---------------------------------------------------------------- state
let S;
function reset() {
    S = {
        seq: 0, nextNode: 2, nextRev: 1, journal: [],
        nodes: new Map([[1, { id: 1, parent: null, name: '', folder: true, smod: Date.now() }]]),
        chunks: new Map(), held: new Set(), thumbs: new Map(), uploads: new Map(),
        sessions: new Map(), stats: { chunkPuts: 0, chunkBytes: 0, starts: 0, finishes: 0, contentPuts: 0, thumbPuts: 0 },
    };
}
reset();

class E extends Error { constructor(status, tag, msg, extra) { super(msg || tag); this.status = status; this.tag = tag; this.extra = extra; } }
const nid = (n) => `n:${n.id}`;
const parseId = (s) => { const m = /^n:(\d+)$/.exec(s || ''); if (!m) throw new E(404, 'not_found'); return +m[1]; };
const cur = (n) => n.versions[n.versions.length - 1];

function trashedTop(n) { for (let x = n; x; x = S.nodes.get(x.parent)) if (x.deleted_at) return x; return null; }
function pathOf(n) {
    if (n.id === 1) return '/';
    const parts = [];
    for (let x = n; x && x.id !== 1; x = S.nodes.get(x.parent)) parts.unshift(x.name);
    return '/' + parts.join('/');
}
function children(n, includeDeleted = false) {
    const out = [];
    for (const c of S.nodes.values()) if (c.parent === n.id && !c.purged && (includeDeleted || !c.deleted_at)) out.push(c);
    return out;
}
function validName(name) {
    const b = Buffer.byteLength(name);
    if (!name || b > 255 || /[\/\x00-\x1f\x7f]/.test(name) || name === '.' || name === '..' || name !== name.trim()) throw new E(400, 'invalid_name');
}
function splitPath(p) {
    if (typeof p !== 'string' || !p.startsWith('/')) throw new E(400, 'bad_request', 'bad path');
    if (p === '/') return [];
    const parts = p.slice(1).split('/');
    parts.forEach(validName);
    if (parts.length > 64) throw new E(400, 'invalid_name');
    return parts;
}
function lookup(path) {
    let n = S.nodes.get(1);
    for (const part of splitPath(path)) {
        const c = children(n).find(c => c.name === part);
        if (!c) return null;
        n = c;
    }
    return n;
}
function resolve(b, prefix = '') {
    const p = b[prefix + 'path'], i = b[prefix + 'id'];
    if ((p == null) === (i == null)) throw new E(400, 'bad_request', 'exactly one of path and id');
    let n;
    if (i != null) { n = S.nodes.get(parseId(i)); if (!n || n.purged || trashedTop(n)) throw new E(404, 'not_found'); }
    else { n = lookup(p); if (!n) throw new E(404, 'not_found'); }
    return n;
}
function entry(n) {
    const top = trashedTop(n);
    const e = { tag: n.folder ? 'folder' : 'file', id: nid(n), parent_id: n.parent ? `n:${n.parent}` : null, name: n.name,
        path: top ? (top.original_path + pathOf(n).slice(pathOf(top).length)) : pathOf(n), server_modified: n.smod };
    if (!n.folder) {
        const v = cur(n);
        Object.assign(e, { size: v.size, content_hash: v.content_hash, rev: v.rev, mtime: v.mtime, server_modified: v.smod,
            mime: mimeOf(n.name), thumbnails: Object.keys(S.thumbs.get(v.content_hash) || {}).map(Number).sort((a, b) => a - b) });
    }
    if (top) { e.deleted_at = n.deleted_at || top.deleted_at; e.original_path = e.path; }
    return e;
}
function journal(n) { S.seq++; S.journal.push({ seq: S.seq, id: n.id }); notify(); }
function autoname(parent, name, isFolder) {
    const taken = new Set(children(parent).map(c => c.name));
    if (!taken.has(name)) return name;
    const dot = name.lastIndexOf('.');
    const [base, ext] = !isFolder && dot > 0 ? [name.slice(0, dot), name.slice(dot)] : [name, ''];
    for (let i = 1; ; i++) { const c = `${base} (${i})${ext}`; if (!taken.has(c)) return c; }
}
function mkdirp(path) {
    let n = S.nodes.get(1);
    for (const part of splitPath(path)) {
        let c = children(n).find(c => c.name === part);
        if (!c) { c = { id: S.nextNode++, parent: n.id, name: part, folder: true, smod: Date.now() }; S.nodes.set(c.id, c); journal(c); }
        else if (!c.folder) throw new E(409, 'not_a_folder');
        n = c;
    }
    return n;
}
function parentFor(path, create) {
    const parts = splitPath(path);
    if (!parts.length) throw new E(400, 'bad_request', 'root');
    const name = parts.pop();
    const ppath = '/' + parts.join('/');
    const p = create ? mkdirp(ppath) : lookup(ppath);
    if (!p) throw new E(404, 'not_found');
    if (!p.folder) throw new E(409, 'not_a_folder');
    return [p, name];
}
function manifestHash(chunks) {
    const buf = Buffer.alloc(chunks.length * 36);
    chunks.forEach(([h, len], i) => { Buffer.from(h, 'hex').copy(buf, i * 36); buf.writeUInt32LE(len, i * 36 + 32); });
    return blake3(buf);
}
function blake3(buf) {
    hasher.begin(true); hasher.push(new Uint8Array(buf.buffer, buf.byteOffset, buf.length));
    return hasher.end().fileHash;
}
function usage() {
    const seen = { current: new Set(), versions: new Set(), trash: new Set() };
    const r = { current: 0, versions: 0, trash: 0 };
    for (const n of S.nodes.values()) {
        if (n.folder || n.purged) continue;
        const tr = !!trashedTop(n);
        n.versions.forEach((v, i) => {
            const k = tr ? 'trash' : (i === n.versions.length - 1 ? 'current' : 'versions');
            if (![...Object.values(seen)].some(s => s.has(v.content_hash))) { r[k] += v.size; }
            seen[k].add(v.content_hash);
        });
    }
    return { used: r.current + r.versions + r.trash, quota: cfg.quota, ...r };
}
function addVersion(n, chunks, size, mtime, user) {
    const v = { rev: `r:${S.nextRev++}`, chunks, size, content_hash: manifestHash(chunks), mtime: mtime || Date.now(), smod: Date.now(), author: user };
    (n.versions = n.versions || []).push(v);
    for (const [h] of chunks) S.held.add(h);
    journal(n);
    return v;
}
// mode add/overwrite/update; returns node or throws
function placeFile(f, user, chunks) {
    const [p, name0] = parentFor(f.path, true);
    let name = name0;
    const ex = children(p).find(c => c.name === name);
    if (ex) {
        if (ex.folder && f.mode !== 'add') throw new E(409, 'conflict');
        if (f.mode === 'overwrite' && !ex.folder) { addVersion(ex, chunks, f.size, f.mtime, user); return ex; }
        if (f.mode === 'update' && !ex.folder) {
            if (cur(ex).rev === f.if_rev) { addVersion(ex, chunks, f.size, f.mtime, user); return ex; }
            if (!f.autorename) throw new E(409, 'rev_mismatch');
            const d = new Date().toISOString().slice(0, 10);
            const dot = name.lastIndexOf('.');
            name = autoname(p, dot > 0 ? `${name.slice(0, dot)} (conflicted copy ${d})${name.slice(dot)}` : `${name} (conflicted copy ${d})`);
        } else if (!f.autorename) throw new E(409, 'conflict');
        else name = autoname(p, name, false);
    }
    const n = { id: S.nextNode++, parent: p.id, name, folder: false, smod: Date.now() };
    S.nodes.set(n.id, n);
    addVersion(n, chunks, f.size, f.mtime, user);
    return n;
}
function checkPlace(f) {
    // per-file problems detectable at start (mirror of placeFile without side effects)
    const parts = splitPath(f.path);
    if (!parts.length) throw new E(400, 'bad_request');
    let n = S.nodes.get(1);
    for (const part of parts.slice(0, -1)) { const c = children(n).find(c => c.name === part); if (!c) return; if (!c.folder) throw new E(409, 'not_a_folder'); n = c; }
    const ex = children(n).find(c => c.name === parts[parts.length - 1]);
    if (!ex) return;
    if (f.mode === 'add' && !f.autorename) throw new E(409, 'conflict');
    if (f.mode === 'update' && !ex.folder && cur(ex).rev !== f.if_rev && !f.autorename) throw new E(409, 'rev_mismatch');
}

// ---------------------------------------------------------------- longpoll
const waiters = new Set();
function notify() { for (const w of waiters) w(); }

// cursors: base64url JSON {s: scopeId, r: recursive, q: seq, o: offset (paging) }
const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const dec = (c) => { try { return JSON.parse(Buffer.from(c, 'base64url').toString()); } catch { throw new E(400, 'bad_request', 'bad cursor'); } };
function inScope(n, scope, rec) {
    if (trashedTop(n) || n.purged) return false;
    if (!rec) return n.parent === scope;
    for (let x = S.nodes.get(n.parent); x; x = S.nodes.get(x.parent)) if (x.id === scope) return true;
    return false;
}
function listAll(scope, rec) {
    const sn = S.nodes.get(scope);
    const sort = (a, b) => (b.folder - a.folder) || (Buffer.compare(Buffer.from(a.name), Buffer.from(b.name)));
    if (!rec) return children(sn).sort(sort);
    const out = [];
    const walk = (n) => { for (const c of children(n).sort(sort)) { out.push(c); if (c.folder) walk(c); } };
    walk(sn);
    return out;
}
function page(c, limit) {
    limit = Math.min(Math.max(+limit || 500, 1), 2000);
    if (c.o != null) {
        const all = listAll(c.s, c.r);
        const slice = all.slice(c.o, c.o + limit);
        const more = c.o + limit < all.length;
        return { entries: slice.map(entry), cursor: enc(more ? { ...c, o: c.o + limit } : { s: c.s, r: c.r, q: c.q }), has_more: more };
    }
    const sn = S.nodes.get(c.s);
    if (!sn || trashedTop(sn) || sn.purged) throw new E(409, 'cursor_reset');
    const changed = [];
    const seen = new Set();
    let last = c.q;
    for (const j of S.journal) {
        if (j.seq <= c.q) continue;
        last = j.seq;
        if (seen.has(j.id)) continue;
        const n = S.nodes.get(j.id);
        const wasHere = n.parent != null; // approximate: report any touched node under scope or deleted
        if (inScope(n, c.s, c.r)) { changed.push(entry(n)); seen.add(j.id); }
        else if (wasHere) { changed.push({ tag: 'deleted', id: nid(n), parent_id: `n:${n.parent}`, name: n.name, path: pathOf(n), deleted_at: n.deleted_at || Date.now() }); seen.add(j.id); }
        if (changed.length >= limit) break;
    }
    const more = changed.length >= limit && last < S.seq;
    return { entries: changed, cursor: enc({ s: c.s, r: c.r, q: last }), has_more: more };
}

// ---------------------------------------------------------------- zip (stored, no ZIP64: mock only)
const CRC = (() => { const t = new Uint32Array(256); for (let i = 0; i < 256; i++) { let c = i; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; t[i] = c >>> 0; } return t; })();
function crc32(buf) { let c = ~0; for (let i = 0; i < buf.length; i++) c = CRC[(c ^ buf[i]) & 0xff] ^ (c >>> 8); return (~c) >>> 0; }
function zip(items) {
    const parts = [], cd = []; let off = 0;
    for (const [name, data] of items) {
        const nb = Buffer.from(name), d = data || Buffer.alloc(0), crc = crc32(d);
        const h = Buffer.alloc(30); h.writeUInt32LE(0x04034b50, 0); h.writeUInt16LE(20, 4); h.writeUInt16LE(0x800, 6);
        h.writeUInt32LE(crc, 14); h.writeUInt32LE(d.length, 18); h.writeUInt32LE(d.length, 22); h.writeUInt16LE(nb.length, 26);
        const c = Buffer.alloc(46); c.writeUInt32LE(0x02014b50, 0); c.writeUInt16LE(20, 4); c.writeUInt16LE(20, 6); c.writeUInt16LE(0x800, 8);
        c.writeUInt32LE(crc, 16); c.writeUInt32LE(d.length, 20); c.writeUInt32LE(d.length, 24); c.writeUInt16LE(nb.length, 28); c.writeUInt32LE(off, 42);
        parts.push(h, nb, d); cd.push(c, nb); off += 30 + nb.length + d.length;
    }
    const cdb = Buffer.concat(cd), e = Buffer.alloc(22);
    e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(items.length, 8); e.writeUInt16LE(items.length, 10); e.writeUInt32LE(cdb.length, 12); e.writeUInt32LE(off, 16);
    return Buffer.concat([...parts, cdb, e]);
}
const content = (v) => Buffer.concat(v.chunks.map(([h]) => S.chunks.get(h)));

// ---------------------------------------------------------------- HTTP
function send(res, status, body, headers = {}) {
    if (body === undefined || body === null) { res.writeHead(status, headers); return res.end(); }
    if (Buffer.isBuffer(body) || typeof body === 'string') { res.writeHead(status, headers); return res.end(body); }
    res.writeHead(status, { 'Content-Type': 'application/json', ...headers });
    res.end(JSON.stringify(body));
}
const readBody = (req, max = 9 << 20) => new Promise((ok, fail) => {
    const bufs = []; let n = 0;
    req.on('data', d => { n += d.length; if (n > max) { fail(new E(413, 'too_large')); req.destroy(); } else bufs.push(d); });
    req.on('end', () => ok(Buffer.concat(bufs))); req.on('error', fail);
});
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const cookies = (req) => Object.fromEntries((req.headers.cookie || '').split(/;\s*/).filter(Boolean).map(c => c.split('=')));

function auth(req) {
    const sid = cookies(req).flynas_session;
    const s = sid && S.sessions.get(sid);
    if (!s) throw new E(401, 'unauthorized');
    if (req.method !== 'GET' && req.method !== 'HEAD' && req.headers['x-csrf-token'] !== s.csrf) throw new E(403, 'csrf');
    return s;
}

function serveStatic(req, res, url) {
    let p = decodeURIComponent(url.pathname);
    if (p.endsWith('/')) p += 'index.html';
    const f = normalize(join(STATIC, p));
    if (!f.startsWith(STATIC)) return send(res, 403, 'forbidden');
    let st; try { st = statSync(f); } catch { return send(res, 404, 'not found'); }
    if (st.isDirectory()) return send(res, 301, null, { Location: url.pathname + '/' });
    res.writeHead(200, { 'Content-Type': MIME[extname(f)] || 'application/octet-stream', 'Content-Length': st.size, 'Cache-Control': 'no-cache' });
    if (req.method === 'HEAD') return res.end();
    createReadStream(f).pipe(res);
}

function sendContent(req, res, n, v, dl) {
    const data = content(v);
    const size = data.length;
    const h = { 'Content-Type': mimeOf(n.name), 'Accept-Ranges': 'bytes', ETag: `"${v.content_hash}"`,
        'Last-Modified': new Date(v.smod).toUTCString(), 'Drive-Content-Hash': v.content_hash, 'Drive-Rev': v.rev,
        'Content-Disposition': `${dl ? 'attachment' : 'inline'}; filename*=UTF-8''${encodeURIComponent(n.name)}`,
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': "sandbox; default-src 'none'; img-src 'self' data:; media-src 'self'; style-src 'unsafe-inline'",
        'Cache-Control': 'private, no-cache' };
    if (req.headers['if-none-match'] === `"${v.content_hash}"`) return send(res, 304, null, h);
    const range = req.headers.range;
    const ifr = req.headers['if-range'];
    let m = range && (!ifr || ifr === h.ETag) && /^bytes=(\d*)-(\d*)$/.exec(range);
    if (m) {
        let a, b;
        if (m[1] === '') { a = Math.max(0, size - +m[2]); b = size - 1; } else { a = +m[1]; b = m[2] === '' ? size - 1 : Math.min(+m[2], size - 1); }
        if (a >= size || a > b) return send(res, 416, null, { 'Content-Range': `bytes */${size}` });
        res.writeHead(206, { ...h, 'Content-Range': `bytes ${a}-${b}/${size}`, 'Content-Length': b - a + 1 });
        return res.end(req.method === 'HEAD' ? undefined : data.subarray(a, b + 1));
    }
    res.writeHead(200, { ...h, 'Content-Length': size });
    res.end(req.method === 'HEAD' ? undefined : data);
}

const RPC = {
    'files/get_metadata': (b) => entry(resolve(b)),
    'files/list': (b) => {
        const n = resolve(b);
        if (!n.folder) throw new E(409, 'not_a_folder');
        return page({ s: n.id, r: !!b.recursive, q: S.seq, o: 0 }, b.limit);
    },
    'files/list/continue': (b) => page(dec(b.cursor), b.limit),
    'files/list/get_latest_cursor': (b) => { const n = resolve(b); return { cursor: enc({ s: n.id, r: !!b.recursive, q: S.seq }) }; },
    'files/create_folder': (b) => {
        if (b.parents) { const n = mkdirp(b.path); return entry(n); }
        const [p, name0] = parentFor(b.path, false);
        let name = name0;
        if (children(p).some(c => c.name === name)) { if (!b.autorename) throw new E(409, 'conflict'); name = autoname(p, name, true); }
        const n = { id: S.nextNode++, parent: p.id, name, folder: true, smod: Date.now() };
        S.nodes.set(n.id, n); journal(n); return entry(n);
    },
    'files/move': (b) => {
        const n = resolve(b, 'from_');
        if (n.id === 1) throw new E(400, 'bad_request');
        if (b.if_rev && !n.folder && cur(n).rev !== b.if_rev) throw new E(409, 'rev_mismatch');
        if (b.to_path === pathOf(n)) return entry(n);
        const [p, name0] = parentFor(b.to_path, false);
        for (let x = p; x; x = S.nodes.get(x.parent)) if (x.id === n.id) throw new E(400, 'cycle');
        let name = name0;
        if (children(p).some(c => c.name === name && c !== n)) { if (!b.autorename) throw new E(409, 'conflict'); name = autoname(p, name, n.folder); }
        n.parent = p.id; n.name = name; journal(n); return entry(n);
    },
    'files/copy': (b, s) => {
        const n = resolve(b, 'from_');
        const [p, name0] = parentFor(b.to_path, false);
        for (let x = p; x; x = S.nodes.get(x.parent)) if (x.id === n.id) throw new E(400, 'cycle');
        let name = name0;
        if (children(p).some(c => c.name === name)) { if (!b.autorename) throw new E(409, 'conflict'); name = autoname(p, name, n.folder); }
        const dup = (src, parent, nm) => {
            const c = { id: S.nextNode++, parent, name: nm, folder: src.folder, smod: Date.now() };
            S.nodes.set(c.id, c);
            if (src.folder) { journal(c); for (const k of children(src)) dup(k, c.id, k.name); }
            else { const v = cur(src); addVersion(c, v.chunks, v.size, v.mtime, s.user.username); }
            return c;
        };
        return entry(dup(n, p.id, name));
    },
    'files/delete': (b) => {
        const n = resolve(b);
        if (n.id === 1) throw new E(400, 'bad_request');
        if (b.if_rev && !n.folder && cur(n).rev !== b.if_rev) throw new E(409, 'rev_mismatch');
        const path = pathOf(n);
        n.deleted_at = Date.now(); n.original_path = path; journal(n);
        return { tag: 'deleted', id: nid(n), parent_id: `n:${n.parent}`, name: n.name, path, deleted_at: n.deleted_at };
    },
    'files/list_trash': () => {
        const tops = [...S.nodes.values()].filter(n => n.deleted_at && !n.purged && trashedTop(n) === n).sort((a, b) => b.deleted_at - a.deleted_at);
        return { entries: tops.map(entry), cursor: enc({ trash: 1 }), has_more: false };
    },
    'files/restore': (b) => {
        const n = S.nodes.get(parseId(b.id));
        if (!n || !n.deleted_at || n.purged) throw new E(404, 'not_found');
        const [p, name0] = parentFor(b.to_path || n.original_path, true);
        n.parent = p.id; n.name = autoname(p, name0, n.folder); delete n.deleted_at; delete n.original_path;
        journal(n); return entry(n);
    },
    'files/purge': (b) => {
        const n = S.nodes.get(parseId(b.id));
        if (!n || !n.deleted_at || n.purged) throw new E(404, 'not_found');
        const kill = (x) => { x.purged = true; for (const c of children(x, true)) kill(c); };
        kill(n); return {};
    },
    'files/empty_trash': () => {
        let k = 0;
        for (const n of [...S.nodes.values()]) if (n.deleted_at && !n.purged && trashedTop(n) === n) { RPC['files/purge']({ id: nid(n) }); k++; }
        return { purged: k };
    },
    'files/list_revisions': (b) => {
        const p = b.path != null ? null : S.nodes.get(parseId(b.id));
        const n = p || resolve(b);
        if (!n || n.folder || n.purged) throw new E(404, 'not_found');
        return { is_deleted: !!trashedTop(n), entries: [...n.versions].reverse().slice(0, b.limit || 100)
            .map(v => ({ rev: v.rev, size: v.size, content_hash: v.content_hash, mtime: v.mtime, server_modified: v.smod, author: v.author })) };
    },
    'files/restore_revision': (b, s) => {
        const n = resolve(b);
        const v = n.versions.find(v => v.rev === b.rev);
        if (!v) throw new E(404, 'not_found');
        addVersion(n, v.chunks, v.size, v.mtime, s.user.username);
        return entry(n);
    },
    'files/get_manifest': (b) => {
        const n = resolve(b);
        const v = b.rev ? n.versions.find(v => v.rev === b.rev) : cur(n);
        if (!v) throw new E(404, 'not_found');
        return { size: v.size, content_hash: v.content_hash, rev: v.rev, chunks: v.chunks };
    },
    'files/search': (b) => {
        const q = String(b.query || '').trim();
        if (q.length > 100) throw new E(400, 'bad_request');
        const words = q.toLowerCase().normalize('NFD').replace(/[̀-ͯ]/g, '').split(/\s+/).filter(Boolean);
        const base = lookup(b.path || '/');
        if (!base) throw new E(404, 'not_found');
        const out = [];
        for (const n of S.nodes.values()) {
            if (n.id === 1 || n.purged || trashedTop(n)) continue;
            if (b.kind === 'file' && n.folder || b.kind === 'folder' && !n.folder) continue;
            if (base.id !== 1 && !inScope(n, base.id, true)) continue;
            const nw = n.name.toLowerCase().normalize('NFD').replace(/[̀-ͯ]/g, '').split(/[^\p{L}\p{N}]+/u);
            if (words.every(w => nw.some(x => x.startsWith(w)))) out.push(entry(n));
        }
        const lim = Math.min(b.limit || 100, 1000);
        return { entries: out.slice(0, lim), has_more: out.length > lim };
    },
    'users/get_space_usage': () => usage(),
    'upload/start': (b, s) => {
        S.stats.starts++;
        if (!Array.isArray(b.files) || !b.files.length) throw new E(400, 'bad_request');
        if (b.files.length > 1000) throw new E(413, 'too_many_files');
        const files = [], need = [], needSet = new Set();
        let total = 0;
        b.files.forEach((f, index) => {
            try {
                f.mode = f.mode || 'add';
                if (!Array.isArray(f.chunks)) throw new E(400, 'bad_manifest');
                let sum = 0;
                for (const [h, l] of f.chunks) { if (!/^[0-9a-f]{64}$/.test(h)) throw new E(400, 'bad_request'); if (!(l >= 1 && l <= 4194304)) throw new E(400, 'bad_manifest'); sum += l; }
                if (sum !== f.size) throw new E(400, 'bad_manifest');
                if (f.content_hash && f.content_hash !== manifestHash(f.chunks)) throw new E(400, 'bad_manifest');
                checkPlace(f);
                files.push({ index, status: 'ok', f, done: false });
                total += f.size;
                for (const [h] of f.chunks) if (!needSet.has(h) && !S.held.has(h)) { needSet.add(h); need.push(h); }
            } catch (e) {
                if (!(e instanceof E)) throw e;
                if (e.tag === 'bad_manifest' || e.tag === 'bad_request') throw e;
                files.push({ index, status: 'error', error: { tag: e.tag, message: e.message } });
            }
        });
        if (cfg.quota != null && usage().used + total > cfg.quota) throw new E(507, 'quota_exceeded');
        const id = 'u_' + randomBytes(8).toString('hex');
        const lens = new Map();
        for (const x of files) if (x.f) for (const [h, l] of x.f.chunks) lens.set(h, l);
        S.uploads.set(id, { id, files, need: needSet, lens, user: s.user.username, expires: Date.now() + 86400000 });
        return { upload_id: id, expires: Date.now() + 86400000, files: files.map(x => x.error ? { index: x.index, status: 'error', error: x.error } : { index: x.index, status: 'ok' }), need };
    },
};

async function uploadRoute(req, res, url, s) {
    const m = /^\/drive\/v1\/upload\/([^/]+)(?:\/(chunk)\/([^/]+)|\/(finish|cancel))?$/.exec(url.pathname);
    if (!m) throw new E(404, 'not_found');
    const u = S.uploads.get(m[1]);
    if (!u) throw new E(404, 'upload_not_found');
    if (!m[2] && !m[4]) {
        if (req.method !== 'GET') throw new E(405, 'method_not_allowed');
        return send(res, 200, { upload_id: u.id, expires: u.expires, files: u.files.map(x => ({ index: x.index, path: x.f?.path, size: x.f?.size, status: x.error ? 'error' : x.done ? 'done' : 'pending' })), need: [...u.need].filter(h => !S.chunks.has(h) || !S.held.has(h)) });
    }
    if (m[2]) {
        if (req.method !== 'PUT') throw new E(405, 'method_not_allowed');
        const h = m[3];
        if (!u.lens.has(h)) throw new E(400, 'chunk_not_in_upload');
        const body = await readBody(req, 4194304);
        if (cfg.chunkDelay) await sleep(cfg.chunkDelay);
        S.stats.chunkPuts++; S.stats.chunkBytes += body.length;
        if (blake3(body) !== h) throw new E(422, 'hash_mismatch');
        if (body.length !== u.lens.get(h)) throw new E(422, 'length_mismatch');
        S.chunks.set(h, body); S.held.add(h); u.need.delete(h);
        u.expires = Date.now() + 86400000;
        return send(res, 204);
    }
    if (m[4] === 'cancel') { S.uploads.delete(u.id); return send(res, 200, {}); }
    // finish
    const b = JSON.parse((await readBody(req)).toString() || '{}');
    S.stats.finishes++;
    const want = b.indexes ? new Set(b.indexes) : null;
    const out = [];
    for (const x of u.files) {
        if (x.error || (want && !want.has(x.index))) continue;
        if (x.done) { out.push({ index: x.index, tag: 'ok', entry: entry(x.node) }); continue; }
        const missing = x.f.chunks.map(c => c[0]).filter(h => !S.chunks.has(h));
        if (missing.length) { out.push({ index: x.index, tag: 'error', error: { tag: 'missing_chunks', message: 'missing chunks', missing } }); continue; }
        try { x.node = placeFile(x.f, s.user.username, x.f.chunks); x.done = true; out.push({ index: x.index, tag: 'ok', entry: entry(x.node) }); }
        catch (e) { if (!(e instanceof E)) throw e; out.push({ index: x.index, tag: 'error', error: { tag: e.tag, message: e.message } }); }
    }
    if (u.files.every(x => x.error || x.done)) S.uploads.delete(u.id);
    return send(res, 200, { files: out });
}

async function handle(req, res) {
    const url = new URL(req.url, 'http://x');
    const p = url.pathname;
    if (p === '/__mock/stats') return send(res, 200, S.stats);
    if (p === '/__mock/reset') { const keep = S.sessions; reset(); S.sessions = keep; return send(res, 200, {}); }
    if (p === '/__mock/config') { Object.assign(cfg, JSON.parse((await readBody(req)).toString() || '{}')); return send(res, 200, cfg); }
    if (p === '/api/health') return send(res, 200, { ok: true });
    if (p === '/api/login') {
        const b = JSON.parse((await readBody(req)).toString() || '{}');
        if (!b.username) throw new E(400, 'bad_request');
        return send(res, 200, { auth_method: 'totp', login_token: 'lt_' + Buffer.from(b.username).toString('hex') });
    }
    if (p === '/api/login/verify') {
        const b = JSON.parse((await readBody(req)).toString() || '{}');
        if (b.code !== '000000') return send(res, 401, { error: 'invalid code' });
        const sid = randomBytes(16).toString('hex');
        const username = Buffer.from(String(b.login_token).slice(3), 'hex').toString();
        S.sessions.set(sid, { user: { id: 1, username, is_admin: username === 'admin' }, csrf: randomBytes(16).toString('hex') });
        return send(res, 200, { ok: true }, { 'Set-Cookie': `flynas_session=${sid}; HttpOnly; SameSite=Lax; Path=/` });
    }
    if (p === '/api/logout') { S.sessions.delete(cookies(req).flynas_session); return send(res, 200, { ok: true }); }
    if (!p.startsWith('/drive/v1/')) return serveStatic(req, res, url);

    const s = auth(req);
    const route = p.slice('/drive/v1/'.length);
    if (route === 'session') return send(res, 200, { user: s.user, csrf: s.csrf });
    if (route.startsWith('upload/') && route !== 'upload/start') return uploadRoute(req, res, url, s);
    if (route === 'changes/longpoll') {
        const c = dec(url.searchParams.get('cursor'));
        const t = Math.min(Math.max(+url.searchParams.get('timeout') || 60, 30), 300);
        const has = () => S.journal.some(j => j.seq > c.q && (inScope(S.nodes.get(j.id), c.s, c.r) || true));
        if (has()) return send(res, 200, { changes: true });
        let w;
        const changed = await Promise.race([new Promise(r => { w = () => r(true); waiters.add(w); }), sleep(t * 1000).then(() => false)]);
        waiters.delete(w);
        return send(res, 200, { changes: changed });
    }
    if (route.startsWith('chunks/')) {
        const h = route.slice(7);
        if (!S.chunks.has(h) || !S.held.has(h)) throw new E(404, 'not_found');
        return send(res, 200, S.chunks.get(h), { 'Content-Type': 'application/octet-stream', ETag: `"${h}"`, 'Cache-Control': 'private, max-age=31536000, immutable' });
    }
    if (route === 'files/content') {
        if (req.method === 'PUT') {
            S.stats.contentPuts++;
            const body = await readBody(req, 4194304);
            const q = Object.fromEntries(url.searchParams);
            hasher.begin(false); hasher.push(new Uint8Array(body.buffer, body.byteOffset, body.length));
            const r = hasher.end();
            if (req.headers['drive-content-hash'] && req.headers['drive-content-hash'] !== r.contentHash) throw new E(422, 'hash_mismatch');
            let o = 0;
            for (const [h, l] of r.chunks) { S.chunks.set(h, body.subarray(o, o + l)); o += l; }
            const f = { path: q.path, size: body.length, mtime: +q.mtime || Date.now(), mode: q.mode || 'add', if_rev: q.if_rev, autorename: q.autorename === '1' };
            checkPlace(f);
            if (cfg.quota != null && usage().used + body.length > cfg.quota) throw new E(507, 'quota_exceeded');
            return send(res, 200, entry(placeFile(f, s.user.username, r.chunks)));
        }
        if (req.method !== 'GET' && req.method !== 'HEAD') throw new E(405, 'method_not_allowed');
        const q = Object.fromEntries(url.searchParams);
        const n = resolve({ id: q.id, path: q.path });
        if (n.folder) throw new E(409, 'is_a_folder');
        const v = q.rev ? n.versions.find(v => v.rev === q.rev) : cur(n);
        if (!v) throw new E(404, 'not_found');
        return sendContent(req, res, n, v, q.dl === '1');
    }
    if (route === 'files/thumbnail') {
        const q = Object.fromEntries(url.searchParams);
        const n = S.nodes.get(parseId(q.id));
        if (!n || n.folder) throw new E(404, 'not_found');
        const size = +q.size;
        if (size !== 256 && size !== 2048) throw new E(400, 'bad_request');
        const v = q.rev ? n.versions.find(v => v.rev === q.rev) : cur(n);
        if (!v) throw new E(404, 'not_found');
        if (req.method === 'PUT') {
            S.stats.thumbPuts++;
            const type = req.headers['content-type'];
            if (!['image/webp', 'image/jpeg', 'image/png'].includes(type)) throw new E(415, 'unsupported_media_type');
            const body = await readBody(req, size === 256 ? 65536 : 1048576);
            const t = S.thumbs.get(v.content_hash) || {};
            t[size] = { type, body }; S.thumbs.set(v.content_hash, t);
            journal(n);
            return send(res, 204);
        }
        const t = (S.thumbs.get(v.content_hash) || {})[size];
        if (!t) throw new E(404, 'not_found');
        return send(res, 200, t.body, { 'Content-Type': t.type, 'Cache-Control': q.rev ? 'private, max-age=31536000, immutable' : 'private, no-cache' });
    }
    if (route === 'files/download_zip') {
        const ids = url.searchParams.getAll('id');
        const items = [];
        const add = (n, prefix) => {
            if (n.folder) { items.push([prefix + n.name + '/', null]); for (const c of children(n)) add(c, prefix + n.name + '/'); }
            else items.push([prefix + n.name, content(cur(n))]);
        };
        let name = url.searchParams.get('name') || 'download.zip';
        if (ids.length === 1) {
            const n = resolve({ id: ids[0] });
            if (n.folder) { name = (n.name || 'drive') + '.zip'; for (const c of children(n)) add(c, ''); } else add(n, '');
        } else for (const i of ids) add(resolve({ id: i }), '');
        return send(res, 200, zip(items), { 'Content-Type': 'application/zip', 'Content-Disposition': `attachment; filename*=UTF-8''${encodeURIComponent(name)}` });
    }
    const batch = /^files\/(move|copy|delete)_batch$/.exec(route);
    if (req.method !== 'POST') throw new E(405, 'method_not_allowed');
    const raw = (await readBody(req)).toString();
    let b;
    try { b = raw ? JSON.parse(raw) : {}; } catch { throw new E(400, 'bad_request', 'bad json'); }
    if (batch) {
        return send(res, 200, { entries: (b.entries || []).map(x => {
            try { return { tag: 'ok', entry: RPC['files/' + batch[1]](x, s) }; }
            catch (e) { if (!(e instanceof E)) throw e; return { tag: 'error', error: { tag: e.tag, message: e.message } }; }
        }) });
    }
    const fn = RPC[route];
    if (!fn) throw new E(404, 'not_found', 'no such endpoint');
    return send(res, 200, fn(b, s));
}

http.createServer((req, res) => {
    handle(req, res).catch(e => {
        if (!(e instanceof E)) { console.error(e); e = new E(500, 'internal', String(e)); }
        if (res.headersSent) return res.end();
        send(res, e.status, { error: { tag: e.tag, message: e.message, ...(e.extra || {}) } });
    });
}).listen(PORT, '127.0.0.1', () => console.log(`drive mock on http://localhost:${PORT}/drive/`));
