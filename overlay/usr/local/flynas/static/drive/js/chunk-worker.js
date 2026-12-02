// Web Worker: streams a File (Blob) through the WASM FastCDC + BLAKE3
// chunker in 4 MiB slices, never holding more than one slice in memory.
// In:  {id, file, fileHash?}           Out: {id, type: 'progress', done}
//                                            {id, type: 'done', size, chunks, contentHash, fileHash}
//                                            {id, type: 'error', message}
// {type: 'cancel', id} stops a running job. One job at a time per worker.
import { Chunker } from './chunker.js';

const SLICE = 4 << 20;
let chunker = null;
const cancelled = new Set();

async function getChunker() {
    if (!chunker) {
        const url = new URL('../chunker.wasm', import.meta.url);
        let mod;
        try { mod = await WebAssembly.compileStreaming(fetch(url)); }
        catch { mod = await WebAssembly.compile(await (await fetch(url)).arrayBuffer()); }
        chunker = await Chunker.create(mod);
    }
    return chunker;
}

async function run({ id, file, fileHash }) {
    const ch = await getChunker();
    ch.begin(!!fileHash);
    let last = 0;
    for (let o = 0; o < file.size; o += SLICE) {
        if (cancelled.has(id)) { cancelled.delete(id); postMessage({ id, type: 'cancelled' }); return; }
        const buf = new Uint8Array(await file.slice(o, Math.min(file.size, o + SLICE)).arrayBuffer());
        ch.push(buf);
        const now = performance.now();
        if (now - last > 100) { last = now; postMessage({ id, type: 'progress', done: o + buf.length }); }
    }
    const r = ch.end();
    postMessage({ id, type: 'done', size: r.size, chunks: r.chunks, contentHash: r.contentHash, fileHash: fileHash ? r.fileHash : undefined });
}

// Self-test entry for tools/uitest: hash an in-memory buffer split in `split` pieces.
async function selftest({ id, data, split }) {
    const ch = await getChunker();
    ch.begin(true);
    const u8 = new Uint8Array(data);
    const t0 = performance.now();
    if (!split) ch.push(u8); else for (let o = 0; o < u8.length; o += split) ch.push(u8.subarray(o, o + split));
    const r = ch.end();
    postMessage({ id, type: 'done', ...r, ms: performance.now() - t0 });
}

onmessage = (ev) => {
    const m = ev.data;
    if (m.type === 'cancel') { cancelled.add(m.id); return; }
    const job = m.type === 'selftest' ? selftest(m) : run(m);
    job.catch(e => postMessage({ id: m.id, type: 'error', message: String(e && e.message || e) }));
};
