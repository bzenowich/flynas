// Drive phase 3 exit criterion: a 1 GiB upload from the browser that is
// interrupted by a page reload part-way and resumes from IndexedDB, sending
// only what the server does not have yet. Checks the committed content
// hash against the node chunker and reports the browser's upload rate.
//   TOTP_SECRET=... node test-drive-1g.mjs          (h2dev via run-all tunnel)
//   DRIVE_BASE=https://<pi> ...                     (any FlyNAS)
// Env: SIZE_MB (default 1024), RELOAD_AT (fraction, default 0.4), CHROME,
//      DRIVE_USER, FIXTURE_DIR (default /tmp/flynas-uitest; needs SIZE_MB free,
//      and Chrome copies the File into its IndexedDB blob store: same again).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { openSync, writeSync, closeSync, statSync, existsSync, mkdirSync, rmSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';
import { readFileSync } from 'fs';

const here = dirname(fileURLToPath(import.meta.url));
const STATIC = join(here, '../../overlay/usr/local/flynas/static/drive');
const { Chunker, vectorInput } = await import(join(STATIC, 'js/chunker.js'));
const BASE = process.env.DRIVE_BASE || `https://localhost:${process.env.FLYNAS_PORT || 19443}`;
const USER = process.env.DRIVE_USER || 'admin';
const MB = +(process.env.SIZE_MB || 1024);
const RELOAD_AT = +(process.env.RELOAD_AT || 0.4);
const DIR = process.env.FIXTURE_DIR || '/tmp/flynas-uitest';
const TAG = `uitest-drive1g-${Date.now().toString(36)}`;
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

// --- fixture: SIZE_MB of pseudo-random data, unique per run (no dedup) ---
mkdirSync(DIR, { recursive: true });
const file = join(DIR, `${TAG}.bin`);
const ch = await Chunker.create(readFileSync(join(STATIC, 'chunker.wasm')));
ch.begin(false);
{
    const fd = openSync(file, 'w');
    const seed0 = Date.now() % 1e9;
    for (let i = 0; i < MB / 16; i++) {
        const piece = vectorInput([['prng', (seed0 + i * 7919) >>> 0 || 1, 0, 16 << 20]]);
        ch.push(piece);
        writeSync(fd, piece);
    }
    closeSync(fd);
}
const expect = ch.end();
console.log(`fixture ${MB} MiB, ${expect.chunks.length} chunks, content_hash ${expect.contentHash.slice(0, 16)}…`);

function b32decode(s) {
    const A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'; let bits = 0, v = 0; const out = [];
    for (const c of s.replace(/=+$/, '')) { v = (v << 5) | A.indexOf(c); bits += 5; if (bits >= 8) { out.push((v >>> (bits - 8)) & 0xff); bits -= 8; } }
    return Buffer.from(out);
}
function totp(secret) {
    const msg = Buffer.alloc(8); msg.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
    const hm = createHmac('sha1', b32decode(secret)).update(msg).digest(); const o = hm[19] & 15;
    return String((hm.readUInt32BE(o) & 0x7fffffff) % 1000000).padStart(6, '0');
}

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors'], defaultViewport: { width: 1280, height: 800 },
});
const page = await browser.newPage();
const rpc = (ep, args) => page.evaluate((ep, args) => window.__drive.api.rpc(ep, args), ep, args);
const item = () => page.evaluate(() => window.__drive.up.list().map(i => ({ name: i.name, state: i.state, sent: i.sentBytes, need: i.needBytes, hashed: i.hashedBytes, resumed: !!i.resumed, entry: i.entry, error: i.error }))[0]);
let failed = false, folderId = null;
try {
    await page.goto(BASE + '/drive/', { waitUntil: 'networkidle0' });
    if (await page.$('#loginUser:not([hidden])') && await page.$eval('#login', e => !e.hidden)) {
        await page.type('#loginUser', USER); await page.keyboard.press('Enter');
        await page.waitForSelector('#loginCode', { visible: true });
        await page.type('#loginCode', totp(process.env.TOTP_SECRET)); await page.keyboard.press('Enter');
    }
    await page.waitForSelector('#app:not([hidden])', { timeout: 15000 });
    await page.evaluate(async () => { for (const it of [...window.__drive.up.list()]) await window.__drive.up.cancel(it); });
    folderId = (await rpc('files/create_folder', { path: `/${TAG}` })).id;
    await page.evaluate((t) => { location.hash = '#/' + t; }, TAG);
    await sleep(500);

    const input = await page.$('#filePick');
    await input.uploadFile(file);
    await input.evaluate(i => i.dispatchEvent(new Event('change', { bubbles: true })));
    const t0 = Date.now();
    let tHashed = 0, it;
    for (;;) {
        it = await item();
        if (it && it.state === 'uploading' && !tHashed) tHashed = Date.now();
        if (it && it.state === 'uploading' && it.need && it.sent >= it.need * RELOAD_AT) break;
        if (it && (it.state === 'error' || it.state === 'done')) throw new Error(`unexpected state before reload: ${JSON.stringify(it)}`);
        if (Date.now() - t0 > 600000) throw new Error('timeout before reload');
        await sleep(200);
    }
    const sentBefore = it.sent, tReload = Date.now();
    console.log(`hashing ${((tHashed - t0) / 1000).toFixed(1)} s (${(MB * 1.048576 / ((tHashed - t0) / 1000)).toFixed(0)} MB/s); reload at ${(sentBefore / 1048576).toFixed(0)} MiB sent`);
    let afterBytes = 0;
    // Blob bodies are invisible to puppeteer: look the length up by hash
    const lenOf = new Map(expect.chunks.map(([h, l]) => [h, l]));
    let afterPuts = 0;
    page.on('request', r => { if (r.method() === 'PUT' && r.url().includes('/chunk/')) { afterPuts++; afterBytes += lenOf.get(r.url().split('/chunk/')[1].split('?')[0]) || 0; } });
    await page.reload({ waitUntil: 'domcontentloaded' });
    await page.waitForSelector('#app:not([hidden])', { timeout: 30000 });
    const tBack = Date.now();
    for (;;) {
        it = await item();
        if (it && it.state === 'done') break;
        if (it && (it.state === 'error' || it.state === 'needfile')) throw new Error(`after reload: ${JSON.stringify(it)}`);
        if (Date.now() - tBack > 900000) throw new Error('timeout after reload');
        await sleep(500);
    }
    const tDone = Date.now();
    if (!it.resumed) throw new Error('item was not restored from IndexedDB');
    if (it.entry.content_hash !== expect.contentHash || it.entry.size !== MB << 20)
        throw new Error(`committed ${it.entry.size} bytes, hash ${it.entry.content_hash} != ${expect.contentHash}`);
    const total = MB << 20;
    const upMBs = ((total) / 1e6) / (((tReload - tHashed) + (tDone - tBack)) / 1000);
    console.log(`resumed after reload (${((tBack - tReload) / 1000).toFixed(1)} s to app), finished ${((tDone - tBack) / 1000).toFixed(1)} s later; hash ok`);
    console.log(`upload ~${upMBs.toFixed(0)} MB/s excluding hashing and the reload; total wall ${((tDone - t0) / 1000).toFixed(0)} s`);
    console.log(`after reload sent ${afterPuts} chunks, ${(afterBytes / 1048576).toFixed(0)} MiB, for the ${((total - sentBefore) / 1048576).toFixed(0)} MiB not yet acknowledged at reload`);
    if (afterBytes > total - sentBefore + (6 << 22)) throw new Error('resent more than the missing part plus the in-flight window');
} catch (e) {
    failed = true;
    console.log(e.stack || e.message);
    await page.screenshot({ path: `${DIR}/drive-1g-fail.png` }).catch(() => {});
} finally {
    try {
        if (folderId) { await rpc('files/delete', { id: folderId }); const tr = await rpc('files/list_trash', { limit: 1000 }); for (const e of tr.entries) if ((e.original_path || e.path || '').includes(TAG)) await rpc('files/purge', { id: e.id }); }
        await page.evaluate(async () => { for (const it of [...window.__drive.up.list()]) await window.__drive.up.cancel(it); });
    } catch (e) { console.log('cleanup:', e.message); }
    await browser.close();
    if (existsSync(file)) rmSync(file);
}
console.log(failed ? 'FAILED' : 'PASSED');
process.exit(failed ? 1 : 0);
