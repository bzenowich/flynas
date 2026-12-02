// Drive WASM chunker in headless Chrome, in the same module Web Worker the
// upload queue uses (static/drive/js/chunk-worker.js):
//   1. every shared test vector (tools/drive/vectors/vectors.txt), whole and
//      in odd splits, must match chunk list, manifest hash and file hash;
//   2. throughput: a 256 MiB Blob streamed through the worker's real path
//      (4 MiB slices, chunk + chunk hashes + content hash), and the same with
//      the whole-file hash on; reported in MB/s.
// Needs only the static files, no login:
//   DRIVE_BASE=http://localhost:8099 node test-drive-wasm-chrome.mjs   (mock)
//   node test-drive-wasm-chrome.mjs                       (h2dev tunnel 19443)
import puppeteer from 'puppeteer-core';
import { readFileSync } from 'fs';
import { fileURLToPath } from 'url';
import { dirname, join } from 'path';

const here = dirname(fileURLToPath(import.meta.url));
const BASE = process.env.DRIVE_BASE || `https://localhost:${process.env.FLYNAS_PORT || 19443}`;
const MB = +(process.env.WASM_MB || 256);
const vectorsText = readFileSync(join(here, '../drive/vectors/vectors.txt'), 'utf8');

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors'],
});
let failed = false;
try {
    const page = await browser.newPage();
    page.on('pageerror', e => console.log('pageerror:', e.message));
    // any same-origin page will do; the manifest is tiny and needs no session
    await page.goto(BASE + '/drive/manifest.json');
    const r = await page.evaluate(async (vectorsText, MB) => {
        const { parseVectors, vectorInput } = await import('/drive/js/chunker.js');
        const w = new Worker('/drive/js/chunk-worker.js', { type: 'module' });
        let seq = 0;
        const call = (msg) => new Promise((res, rej) => {
            const id = ++seq;
            const on = (ev) => {
                if (ev.data.id !== id || ev.data.type === 'progress') return;
                w.removeEventListener('message', on);
                ev.data.type === 'error' ? rej(new Error(ev.data.message)) : res(ev.data);
            };
            w.addEventListener('message', on);
            w.postMessage({ ...msg, id });
        });
        const out = { n: 0, fail: [], vectors: 0 };
        for (const v of parseVectors(vectorsText)) {
            out.vectors++;
            const input = vectorInput(v.segments);
            for (const split of [0, 1048576, 65537, 4093]) {
                out.n++;
                const d = await call({ type: 'selftest', data: input.slice().buffer, split });
                if (d.size !== v.size || JSON.stringify(d.chunks) !== JSON.stringify(v.chunks) || d.contentHash !== v.manifest || d.fileHash !== v.file)
                    out.fail.push(`${v.name} split=${split}`);
            }
            // the streaming File path too (4 MiB slices)
            out.n++;
            const d = await call({ file: new Blob([input]), fileHash: true });
            if (d.size !== v.size || JSON.stringify(d.chunks) !== JSON.stringify(v.chunks) || d.contentHash !== v.manifest || d.fileHash !== v.file)
                out.fail.push(`${v.name} stream`);
        }
        // throughput: pseudo-random data (incompressible, realistic chunk spread)
        const big = new Uint8Array(MB << 20);
        const seg = vectorInput([['prng', 12345, 0, 16 << 20]]);
        for (let o = 0; o < big.length; o += seg.length) big.set(seg.subarray(0, Math.min(seg.length, big.length - o)), o);
        for (let o = 0; o < big.length; o += 4096) big[o] ^= (o >>> 12) & 255;   // no repeating 16 MiB pattern
        const blob = new Blob([big]);
        await call({ file: blob.slice(0, 8 << 20) });   // warm up (compile, tier-up)
        let t0 = performance.now();
        const a = await call({ file: blob });
        out.chunkMBs = (MB * 1.048576) / ((performance.now() - t0) / 1000);
        out.chunks = a.chunks.length;
        t0 = performance.now();
        await call({ file: blob, fileHash: true });
        out.bothMBs = (MB * 1.048576) / ((performance.now() - t0) / 1000);
        out.ua = navigator.userAgent;
        w.terminate();
        return out;
    }, vectorsText, MB);
    console.log(`vectors: ${r.vectors} vectors, ${r.n - r.fail.length}/${r.n} runs match in Chrome's worker`);
    for (const f of r.fail) console.log(`  FAIL ${f}`);
    console.log(`throughput (${MB} MiB, ${r.chunks} chunks): chunk+hash ${r.chunkMBs.toFixed(0)} MB/s, with whole-file hash ${r.bothMBs.toFixed(0)} MB/s`);
    console.log(`  ${r.ua}`);
    failed = r.fail.length > 0;
} catch (e) {
    failed = true;
    console.log(e.stack || e.message);
} finally {
    await browser.close();
}
console.log(failed ? 'FAILED' : 'PASSED');
process.exit(failed ? 1 : 0);
