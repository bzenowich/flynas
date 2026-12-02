// Upload queue (docs/drive-api.md §6, storage-design.md §7): hash each file
// in a Web Worker (WASM FastCDC + BLAKE3), upload/start, PUT only the
// `need` chunks with a small parallel window, finish, then make and upload
// thumbnails. Every item is kept in IndexedDB (with its File) so a reload
// resumes: the manifest is reused and GET upload/<id> says which chunks
// are still missing.
import * as api from './api.js';
import * as idb from './idb.js';
import { makeThumbnails } from './thumbs.js';

const SMALL = 256 * 1024;        // single-request upload (§6.2) at or below this
const CHUNK_WINDOW = 6;          // parallel chunk PUTs over all files
const FILE_WINDOW = 3;           // files uploading at once
const HASHERS = Math.min(2, Math.max(1, (navigator.hardwareConcurrency || 2) >> 1));

const items = [];                // in queue order
const listeners = new Set();
let workers = [];
let jobSeq = 0;
let chunkSlots = CHUNK_WINDOW;
const slotWaiters = [];
let notifyTimer = null;
export let globalPaused = false;

export function onChange(fn) { listeners.add(fn); }
function changed(now = false) {
    if (now) { clearTimeout(notifyTimer); notifyTimer = null; listeners.forEach(f => f(items)); return; }
    if (notifyTimer) return;
    notifyTimer = setTimeout(() => { notifyTimer = null; listeners.forEach(f => f(items)); }, 150);
}
export const list = () => items;

// What is persisted (File included: IndexedDB stores Blobs/Files).
function record(it) {
    const { key, file, name, dest, size, mtime, state, paused, hashed, uploadId, entry, error, created, needBytes, mode } = it;
    return { key, file, name, dest, size, mtime, state, paused, hashed, uploadId, entry, error, created, needBytes, mode };
}
async function save(it) {
    if (it.state === 'done' || it.removed) { await idb.del('queue', it.key).catch(() => {}); return; }
    try { await idb.put('queue', record(it)); it.persisted = true; }
    catch (e) {
        // e.g. quota: keep the item without its File; a reload then asks to pick it again
        try { await idb.put('queue', { ...record(it), file: null }); it.persisted = 'nofile'; } catch { it.persisted = false; }
    }
}

// ------------------------------------------------------------ public API

/** Add files: [{file, dest}] (dest = full Drive path). */
export async function add(list, { mode = 'add' } = {}) {
    const added = [];
    for (const { file, dest } of list) {
        const it = { key: `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`, file,
            name: file.name, dest, size: file.size, mtime: file.lastModified || Date.now(), state: 'queued',
            paused: false, hashed: null, uploadId: null, entry: null, error: null, created: Date.now(), mode,
            needBytes: null, sentBytes: 0, hashedBytes: 0 };
        items.push(it);
        added.push(it);
    }
    changed(true);
    await Promise.all(added.map(save));
    pump();
    return added;
}

export async function restore() {
    let recs = [];
    try { recs = await idb.all('queue'); } catch { return; }
    recs.sort((a, b) => a.created - b.created);
    for (const r of recs) {
        if (items.some(i => i.key === r.key)) continue;
        const it = { ...r, sentBytes: 0, hashedBytes: 0, resumed: true };
        if (it.state === 'hashing') it.state = 'queued';
        if (['uploading', 'finishing'].includes(it.state)) it.state = it.hashed || it.size <= SMALL ? 'hashed' : 'queued';
        if (it.state === 'error' && it.error?.tag === 'network') it.state = it.hashed ? 'hashed' : 'queued';
        if (!it.file) it.state = 'needfile';
        items.push(it);
    }
    changed(true);
    pump();
}

export function pause(it) {
    it.paused = true;
    it.ctrl?.abort();
    save(it); changed(true);
}
export function resume(it) {
    it.paused = false;
    if (it.state === 'error') { it.state = it.hashed ? 'hashed' : 'queued'; it.error = null; }
    save(it); changed(true); pump();
}
export function pauseAll(p) {
    globalPaused = p;
    if (p) for (const it of items) it.ctrl?.abort();
    changed(true);
    if (!p) pump();
}
export async function cancel(it) {
    it.removed = true;
    it.ctrl?.abort();
    if (it.job) workers.forEach(w => w.postMessage({ type: 'cancel', id: it.job }));
    const i = items.indexOf(it);
    if (i >= 0) items.splice(i, 1);
    if (it.uploadId && it.state !== 'done') api.rpc(`upload/${it.uploadId}/cancel`, {}).catch(() => {});
    await idb.del('queue', it.key).catch(() => {});
    changed(true); pump();
}
export function clearDone() {
    for (let i = items.length - 1; i >= 0; i--) if (items[i].state === 'done') items.splice(i, 1);
    changed(true);
}
/** Re-attach a File after a reload lost it (must match name and size). */
export function attach(it, file) {
    if (file.name !== it.name || file.size !== it.size) return false;
    it.file = file;
    it.state = it.hashed ? 'hashed' : 'queued';
    it.error = null;
    save(it); changed(true); pump();
    return true;
}

export function stats() {
    let total = 0, done = 0, active = 0;
    for (const it of items) {
        total += it.size;
        done += progressBytes(it);
        if (!['done', 'error', 'needfile'].includes(it.state)) active++;
    }
    return { total, done, active, count: items.length };
}
// bytes "done" for the progress bar: hashing counts half, transfer the other half
export function progressBytes(it) {
    if (it.state === 'done') return it.size;
    if (!it.hashed && it.size > SMALL) return it.hashedBytes / 2;
    const half = it.size > SMALL ? it.size / 2 : 0;
    const need = it.needBytes ?? 0;
    if (!need) return half + (it.state === 'finishing' ? it.size - half : 0);
    return half + (it.size - half) * Math.min(1, it.sentBytes / need);
}

// ------------------------------------------------------------ scheduler

let pumping = false;
function pump() {
    if (pumping) return;
    pumping = true;
    queueMicrotask(() => {
        pumping = false;
        if (globalPaused) return;
        const hashing = items.filter(i => i.state === 'hashing').length;
        const uploading = items.filter(i => ['uploading', 'finishing'].includes(i.state)).length;
        let h = HASHERS - hashing, u = FILE_WINDOW - uploading;
        for (const it of items) {
            if (it.paused || it.removed) continue;
            if (it.state === 'queued' && it.size <= SMALL && u > 0) { u--; upload(it); }
            else if (it.state === 'queued' && h > 0) { h--; hash(it); }
            else if (it.state === 'hashed' && u > 0) { u--; upload(it); }
        }
    });
}

function getWorker(i) {
    if (!workers[i]) {
        const w = new Worker(new URL('./chunk-worker.js', import.meta.url), { type: 'module' });
        w.jobs = new Map();
        w.onmessage = (ev) => { const j = w.jobs.get(ev.data.id); if (j) j(ev.data); };
        w.busy = false;
        workers[i] = w;
    }
    return workers[i];
}

function hash(it) {
    it.state = 'hashing';
    it.hashedBytes = 0;
    changed();
    let wi = 0;
    for (let i = 0; i < HASHERS; i++) if (!getWorker(i).busy) { wi = i; break; }
    const w = getWorker(wi);
    w.busy = true;
    const id = ++jobSeq;
    it.job = id;
    w.jobs.set(id, (m) => {
        if (m.type === 'progress') { it.hashedBytes = m.done; changed(); return; }
        w.jobs.delete(id); w.busy = false; it.job = null;
        if (m.type === 'done') {
            it.hashed = { chunks: m.chunks, contentHash: m.contentHash };
            it.hashedBytes = it.size;
            it.state = 'hashed';
            save(it);
        } else if (m.type === 'error') {
            fail(it, /NotReadable|NotFound/i.test(m.message) ? 'needfile' : 'error', { tag: 'read', message: m.message });
        }
        changed(); pump();
    });
    w.postMessage({ id, file: it.file });
}

function fail(it, state, error) {
    it.state = state;
    it.error = error;
    save(it); changed(true);
}

async function slot(signal) {
    while (chunkSlots <= 0) {
        await new Promise(r => slotWaiters.push(r));
        if (signal.aborted) throw new DOMException('aborted', 'AbortError');
    }
    chunkSlots--;
}
function release() { chunkSlots++; const w = slotWaiters.shift(); if (w) w(); }

async function upload(it) {
    it.state = 'uploading';
    it.ctrl = new AbortController();
    const signal = it.ctrl.signal;
    changed();
    try {
        if (it.size <= SMALL) {
            it.needBytes = it.size;
            const e = await api.putContent(it.dest, it.file, { mode: it.mode, mtime: it.mtime, autorename: true });
            it.sentBytes = it.size;
            return await done(it, e);
        }
        const { chunks, contentHash } = it.hashed;
        const lens = new Map(), offs = new Map();
        let o = 0;
        for (const [h, l] of chunks) { if (!offs.has(h)) { offs.set(h, o); lens.set(h, l); } o += l; }

        let need = null;
        if (it.uploadId) {
            try { need = (await api.request('GET', `upload/${encodeURIComponent(it.uploadId)}`)).need; }
            catch (e) { if (e.tag !== 'upload_not_found') throw e; it.uploadId = null; }
        }
        if (!it.uploadId) {
            const r = await api.rpc('upload/start', { files: [{ path: it.dest, size: it.size, mtime: it.mtime,
                chunks, content_hash: contentHash, mode: it.mode, autorename: true }] });
            const f = r.files[0];
            if (f.status !== 'ok') return fail(it, 'error', f.error);
            it.uploadId = r.upload_id;
            need = r.need;
            it.needBytes = need.reduce((a, h) => a + lens.get(h), 0);
            it.sentBytes = 0;
            await save(it);
        } else if (it.needBytes == null) {
            it.needBytes = need.reduce((a, h) => a + lens.get(h), 0);
        } else {
            // resumed: count what the server already has as sent
            it.sentBytes = Math.max(0, it.needBytes - need.reduce((a, h) => a + lens.get(h), 0));
        }
        changed();

        for (let round = 0; round < 3; round++) {
            let next = 0, firstErr = null;
            const runOne = async () => {
                while (next < need.length && !firstErr) {
                    const h = need[next++];
                    await slot(signal);
                    try {
                        if (signal.aborted || it.paused || globalPaused) throw new DOMException('aborted', 'AbortError');
                        const off = offs.get(h), len = lens.get(h);
                        await api.putChunk(it.uploadId, h, it.file.slice(off, off + len), signal);
                        it.sentBytes += len;
                        changed();
                    } catch (e) { firstErr = firstErr || e; } finally { release(); }
                }
            };
            await Promise.all(Array.from({ length: Math.min(CHUNK_WINDOW, need.length) }, runOne));
            if (firstErr) throw firstErr;
            it.state = 'finishing'; changed();
            const fr = await api.rpc(`upload/${encodeURIComponent(it.uploadId)}/finish`, {});
            const f = fr.files.find(x => x.index === 0) || fr.files[0];
            if (f && f.tag === 'ok') return await done(it, f.entry);
            if (f && f.error?.tag === 'missing_chunks') { need = f.error.missing || []; it.state = 'uploading'; continue; }
            return fail(it, 'error', f ? f.error : { tag: 'internal', message: 'no finish result' });
        }
        fail(it, 'error', { tag: 'missing_chunks', message: 'chunks still missing after retries' });
    } catch (e) {
        if (e.name === 'AbortError' || it.paused || globalPaused) {
            if (!it.removed) { it.state = it.size <= SMALL ? 'queued' : 'hashed'; save(it); }
        } else if (e.name === 'NotReadableError' || e.name === 'NotFoundError') {
            fail(it, 'needfile', { tag: 'read', message: 'the file can no longer be read; pick it again' });
        } else if (e.tag === 'upload_not_found') {
            it.uploadId = null; it.state = 'hashed'; save(it);
        } else {
            fail(it, 'error', { tag: e.tag || 'error', message: e.message });
        }
    } finally {
        it.ctrl = null;
        changed(true);
        pump();
    }
}

async function done(it, entry) {
    it.entry = entry;
    it.state = 'done';
    await save(it);
    changed(true);
    listeners.forEach(f => f(items, it));
    if (it.file && /^(image|video)\//.test(it.file.type || entry.mime || '')) {
        makeThumbnails(it.file, entry).then((sizes) => {
            if (sizes.length) { entry.thumbnails = sizes; listeners.forEach(f => f(items, it, 'thumb')); }
        }).catch(() => {});
    }
}
