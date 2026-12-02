// FlyNAS Drive web UI test (storage-design.md §7, §10 phase 3), desktop
// (1280x800) and phone (390x844, touch) viewports:
//   browse + create folder, upload (small/single-request, multi-chunk,
//   image with client thumbnail), reload in the middle of an upload that
//   then resumes without resending chunks, dedup re-upload sending 0 chunk
//   bytes, previews (markdown, text, image, PDF via pdf.js, audio with
//   Range), rename, move, copy, versions + restore, trash + restore,
//   search, keyboard; phone: bottom bar, long-press select, swipe viewer.
//
// Against h2dev (default; run-all.sh provides the tunnel + TOTP_SECRET):
//   TOTP_SECRET=... node test-drive-ui.mjs
// Against the mock (tools/drive-ui-mock/server.mjs):
//   DRIVE_BASE=http://localhost:8099 MOCK=1 node test-drive-ui.mjs
// Env: CHROME, DRIVE_USER (default admin), KEEP=1 keeps the test folder,
//      SHOTS=dir for screenshots (default /tmp/flynas-uitest).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { mkdirSync } from 'fs';
import { makeFixtures } from './drive-fixtures.mjs';

const MOCK = process.env.MOCK === '1';
const BASE = process.env.DRIVE_BASE || `https://localhost:${process.env.FLYNAS_PORT || 19443}`;
const USER = process.env.DRIVE_USER || 'admin';
const SHOTS = process.env.SHOTS || '/tmp/flynas-uitest';
const TAG = `uitest-drive-${Date.now().toString(36)}`;
const ROOT = `/${TAG}`;
mkdirSync(SHOTS, { recursive: true });
const fx = makeFixtures(`/tmp/flynas-uitest/drive-fixtures`, { tag: 'x', seed: Date.now() % 1e9 });

function b32decode(s) {
    const A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
    let bits = 0, value = 0; const out = [];
    for (const c of s.replace(/=+$/, '')) { value = (value << 5) | A.indexOf(c); bits += 5; if (bits >= 8) { out.push((value >>> (bits - 8)) & 0xff); bits -= 8; } }
    return Buffer.from(out);
}
function totp(secret) {
    const msg = Buffer.alloc(8); msg.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
    const hm = createHmac('sha1', b32decode(secret)).update(msg).digest(); const o = hm[19] & 15;
    return String((hm.readUInt32BE(o) & 0x7fffffff) % 1000000).padStart(6, '0');
}
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
let passed = 0;
const ok = (what) => { passed++; console.log(`  ok  ${what}`); };
function assert(c, what) { if (!c) throw new Error(`FAIL: ${what}`); }
async function until(fn, what, ms = 20000, every = 150) {
    const t0 = Date.now();
    for (;;) {
        let v; try { v = await fn(); } catch (e) { v = null; }
        if (v) return v;
        if (Date.now() - t0 > ms) throw new Error(`timeout: ${what}`);
        await sleep(every);
    }
}

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors', '--window-size=1280,800'],
    defaultViewport: { width: 1280, height: 800 },
});
const page = await browser.newPage();
const errors = [];
page.on('pageerror', e => errors.push(e.message));
page.on('console', m => { if (m.type() === 'error' && !/status of (401|404|409)/.test(m.text())) errors.push(m.text()); });
let chunkPuts = 0, rangeReqs = 0;
page.on('request', r => { if (r.method() === 'PUT' && r.url().includes('/chunk/')) chunkPuts++; if (r.headers().range) rangeReqs++; });

const D = (fn, ...a) => page.evaluate(fn, ...a);
const rpc = (ep, args) => D((ep, args) => window.__drive.api.rpc(ep, args), ep, args);
const rowSel = (name) => `#list .row.item[data-name="${name.replace(/"/g, '\\"')}"]`;
const rows = () => D(() => [...document.querySelectorAll('#list .row.item')].map(r => r.dataset.name));
async function goPath(p) {
    const h = '#' + p.split('/').map(encodeURIComponent).join('/');
    await D((h) => { if (location.hash === h) return window.__drive.load(); location.hash = h; }, h);
    await settle();
}
async function settle() { await until(() => D(() => !document.querySelector('#list.loading')), 'list loaded'); await sleep(150); }
// rows are re-rendered by debounced refreshes / the longpoll: retry a click
// whose element went away under it
async function clickRow(name, opts) {
    for (let k = 0; ; k++) {
        try { await page.waitForSelector(rowSel(name), { visible: true, timeout: 10000 }); return await page.click(rowSel(name), opts); }
        catch (e) { if (k > 4 || !/detached|not clickable|No node/.test(e.message)) throw e; await sleep(200); }
    }
}
async function click(sel) { await page.waitForSelector(sel, { visible: true, timeout: 10000 }); await page.click(sel); }
async function uploadFiles(paths) {
    const input = await page.$('#filePick');
    await input.uploadFile(...paths);
    await input.evaluate(i => i.dispatchEvent(new Event('change', { bubbles: true })));
}
const upItems = () => D(() => window.__drive.up.list().map(i => ({ name: i.name, state: i.state, needBytes: i.needBytes, size: i.size, sent: i.sentBytes, resumed: !!i.resumed, entry: i.entry, error: i.error })));
async function waitUploads(names, ms = 120000) {
    return until(async () => {
        const it = await upItems();
        const bad = it.find(i => names.includes(i.name) && (i.state === 'error' || i.state === 'needfile'));
        if (bad) throw new Error(`upload ${bad.name} failed: ${JSON.stringify(bad.error)}`);
        return names.every(n => it.some(i => i.name === n && i.state === 'done')) && it;
    }, `uploads ${names}`, ms).catch(async e => { console.log('upload state:', JSON.stringify(await upItems().catch(() => null))); throw e; });
}
async function login() {
    await page.waitForSelector('#loginUser', { visible: true });
    await page.type('#loginUser', USER);
    await page.keyboard.press('Enter');
    await page.waitForSelector('#loginCode', { visible: true });
    await page.type('#loginCode', MOCK ? '000000' : totp(process.env.TOTP_SECRET));
    await page.keyboard.press('Enter');
    await page.waitForSelector('#app:not([hidden])', { timeout: 15000 });
    await settle();
}
async function cleanup() {
    try {
        const t = await rpc('files/get_metadata', { path: ROOT }).catch(() => null);
        if (t) await rpc('files/delete', { id: t.id });
        const tr = await rpc('files/list_trash', { limit: 1000 });
        for (const e of tr.entries) if ((e.original_path || e.path).startsWith(ROOT)) await rpc('files/purge', { id: e.id }).catch(() => {});
        await D(async () => { for (const it of [...window.__drive.up.list()]) await window.__drive.up.cancel(it); });
    } catch (e) { console.log('cleanup:', e.message); }
}

let failed = false;
try {
    // ---------------------------------------------------------------- login + browse
    console.log('desktop');
    await page.goto(BASE + '/drive/', { waitUntil: 'networkidle0' });
    await login();
    ok('login through the Drive login form');
    await D(async () => { for (const it of [...window.__drive.up.list()]) await window.__drive.up.cancel(it); });

    // create the test root folder through the UI
    await click('#newBtn');
    await click('[data-menu="newfolder"]');
    await page.waitForSelector('#dlgInput');
    await page.$eval('#dlgInput', i => { i.value = ''; });
    await page.type('#dlgInput', TAG);
    await page.keyboard.press('Enter');
    await until(async () => (await rows()).includes(TAG), 'new folder row');
    ok('create folder (New → New folder)');
    await clickRow(TAG, { count: 2 });
    await until(() => D(() => location.hash.includes('uitest-drive')), 'navigated');
    await settle();
    assert((await page.$eval('#crumbs', e => e.textContent)).includes(TAG), 'breadcrumb shows folder');
    ok('open folder by double-click, breadcrumbs');
    await D(() => window.__drive.api.rpc('files/create_folder', { path: location.hash.slice(1).split('/').map(decodeURIComponent).join('/') + '/Sub' }));

    // ---------------------------------------------------------------- upload
    const small = ['readme.md', 'notes.txt', 'photo.png', 'second.png', 'doc.pdf', 'tone.wav', 'big.bin'];
    chunkPuts = 0;
    await uploadFiles(small.map(n => fx[n].path));
    await waitUploads(small);
    await goPath(ROOT);
    await until(async () => { const r = await rows(); return small.every(n => r.includes(n)); }, 'rows after upload', 10000);
    const meta = await rpc('files/list', { path: ROOT });
    for (const n of small) {
        const e = meta.entries.find(x => x.name === n);
        assert(e && e.size === fx[n].size, `${n} size`);
        assert(e.content_hash === fx[n].hash, `${n} content_hash matches the node chunker (${e.content_hash} vs ${fx[n].hash})`);
    }
    assert(chunkPuts >= 2, `big.bin sent as chunks (${chunkPuts} chunk PUTs)`);
    ok(`upload 7 files (single-request + ${chunkPuts} chunk PUTs), content hashes match`);
    const photo = await until(async () => { const e = await rpc('files/get_metadata', { path: `${ROOT}/photo.png` }); return (e.thumbnails || []).includes(256) && e; }, 'thumbnail stored', 20000);
    const thumbOk = await D(async (u) => { const r = await fetch(u); const b = await r.blob(); return r.ok && /image\/(webp|jpeg)/.test(b.type) && b.size > 100 && b.size <= 65536; },
        `/drive/v1/files/thumbnail?id=${encodeURIComponent(photo.id)}&rev=${encodeURIComponent(photo.rev)}&size=256`);
    assert(thumbOk, 'thumbnail fetch');
    await settle();
    await until(() => page.$(`${rowSel('photo.png')} .thumb img`), 'thumbnail shown in list', 8000);
    ok('client thumbnail uploaded (256, webp/jpeg ≤ 64 KiB) and shown in the list');

    // ---------------------------------------------------------------- dedup re-upload
    await D(() => window.__drive.up.clearDone());
    await goPath(`${ROOT}/Sub`);
    chunkPuts = 0;
    await uploadFiles([fx['big.bin'].path]);
    let items = await waitUploads(['big.bin']);
    const dd = items.filter(i => i.name === 'big.bin').pop();
    assert(dd.needBytes === 0 && chunkPuts === 0, `dedup re-upload sent ${chunkPuts} chunk PUTs, need ${dd.needBytes} bytes`);
    assert(dd.entry.content_hash === fx['big.bin'].hash, 'dedup copy hash');
    ok('re-upload of known content: 0 chunk bytes sent');
    await D(() => window.__drive.up.clearDone());

    // ---------------------------------------------------------------- reload mid-upload, resume
    await goPath(ROOT);
    const cdp = await page.createCDPSession();
    await cdp.send('Network.enable');
    await cdp.send('Network.emulateNetworkConditions', { offline: false, latency: 5, downloadThroughput: -1, uploadThroughput: 6 * 1024 * 1024 });
    chunkPuts = 0;
    const firstSent = [];
    const onReq = (r) => { if (r.method() === 'PUT' && r.url().includes('/chunk/')) firstSent.push(r.url().split('/chunk/')[1]); };
    page.on('request', onReq);
    await uploadFiles([fx['resume.bin'].path]);
    await until(async () => { const i = (await upItems()).find(x => x.name === 'resume.bin'); return i && i.state === 'uploading' && i.sent >= 8 << 20; }, 'resume.bin partly sent', 60000, 100);
    const before = (await upItems()).find(x => x.name === 'resume.bin');
    await page.reload({ waitUntil: 'domcontentloaded' });
    page.off('request', onReq);
    const afterSent = [];
    const onReq2 = (r) => { if (r.method() === 'PUT' && r.url().includes('/chunk/')) afterSent.push(r.url().split('/chunk/')[1]); };
    page.on('request', onReq2);
    await page.waitForSelector('#app:not([hidden])', { timeout: 15000 });
    const resumed = await until(async () => (await upItems()).find(x => x.name === 'resume.bin' && x.resumed), 'restored queue item after reload', 10000);
    await cdp.send('Network.emulateNetworkConditions', { offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1 });
    items = await waitUploads(['resume.bin'], 180000);
    page.off('request', onReq2);
    const r1 = items.find(x => x.name === 'resume.bin');
    assert(r1.entry.content_hash === fx['resume.bin'].hash && r1.entry.size === fx['resume.bin'].size, 'resumed upload hash');
    const totalChunks = (await rpc('files/get_manifest', { path: r1.entry.path })).chunks.length;
    const resent = afterSent.filter(h => firstSent.includes(h)).length;
    // chunks whose PUT was in flight at the reload may be sent again; nothing that completed should be
    assert(afterSent.length < totalChunks && afterSent.length + firstSent.length <= totalChunks + 6,
        `after reload sent ${afterSent.length} of ${totalChunks} chunks (${resent} repeated, ${firstSent.length} before)`);
    ok(`reload at ${(before.sent / 1048576).toFixed(0)} MiB resumed from IndexedDB: ${firstSent.length} chunk PUTs before, ${afterSent.length} after (${resent} in flight at reload), of ${totalChunks}`);
    assert(resumed.state !== 'error', 'resumed state');
    await D(() => window.__drive.up.clearDone());
    await settle();

    // ---------------------------------------------------------------- previews
    await goPath(ROOT);
    await clickRow('readme.md');
    await until(() => D(() => document.querySelector('#details .preview-md h1')?.textContent.includes('Drive test')), 'markdown preview');
    assert(await D(() => !document.querySelector('#details .preview-md script') && document.querySelector('#details .preview-md').textContent.includes('<script>')), 'markdown escapes HTML');
    ok('details pane: markdown rendered, HTML escaped');
    await clickRow('notes.txt');
    await until(() => D(() => document.querySelector('#details .preview-text')?.textContent.startsWith('plain text file')), 'text preview');
    ok('details pane: text preview');
    await clickRow('photo.png');
    await page.keyboard.press('Enter');
    await until(() => D(() => { const i = document.querySelector('#vBody img'); return i && i.complete && i.naturalWidth === 640; }), 'image in viewer');
    ok('viewer: image (Enter opens)');
    await page.keyboard.press('ArrowRight');
    await until(() => D(() => document.querySelector('#vName').textContent === 'readme.md' || document.querySelector('#vBody').dataset.kind !== 'image'), 'viewer next');
    // walk to the PDF
    for (let k = 0; k < 10 && (await D(() => document.querySelector('#vName').textContent)) !== 'doc.pdf'; k++) await page.keyboard.press(k < 5 ? 'ArrowLeft' : 'ArrowRight');
    assert((await D(() => document.querySelector('#vName').textContent)) === 'doc.pdf', 'navigate to doc.pdf');
    await until(() => D(() => document.querySelector('#vBody canvas.pdf-page[data-rendered="1"]')), 'pdf.js rendered page 1', 20000);
    assert(await D(() => !document.querySelector('#vBody iframe')), 'no iframe for PDF');
    ok('viewer: PDF rendered by pdf.js from a fetched blob');
    rangeReqs = 0;
    for (let k = 0; k < 10 && (await D(() => document.querySelector('#vName').textContent)) !== 'tone.wav'; k++) await page.keyboard.press('ArrowRight');
    await until(() => D(() => { const a = document.querySelector('#vBody audio'); return a && a.readyState >= 1 && Math.abs(a.duration - 2) < 0.1; }), 'audio metadata');
    assert(rangeReqs > 0, 'audio element used Range requests');
    ok('viewer: audio plays from the content URL with Range');
    await page.keyboard.press('Escape');
    await until(() => D(() => document.querySelector('#viewer').hidden), 'viewer closed');

    // ---------------------------------------------------------------- rename (F2), move, copy
    await clickRow('second.png');
    await page.keyboard.press('F2');
    await page.waitForSelector('#dlgInput');
    await page.$eval('#dlgInput', i => { i.value = ''; });
    await page.type('#dlgInput', 'renamed.png');
    await page.keyboard.press('Enter');
    await until(async () => (await rows()).includes('renamed.png'), 'renamed row');
    ok('rename with F2');
    await clickRow('renamed.png');
    await click('.sel-actions [data-action="move"]');
    await page.waitForSelector('.picker-item[data-name="Sub"]');
    await page.click('.picker-item[data-name="Sub"]');
    await until(() => D(() => document.querySelector('.picker-path').textContent.includes('Sub')), 'picker in Sub');
    await page.click('[data-dlg="ok"]');
    await until(async () => !(await rows()).includes('renamed.png'), 'moved away');
    assert((await rpc('files/get_metadata', { path: `${ROOT}/Sub/renamed.png` })).tag === 'file', 'moved file in Sub');
    ok('move via the folder picker');
    await clickRow('notes.txt');
    await click('.sel-actions [data-action="copy"]');
    await page.waitForSelector('.picker-item[data-name="Sub"]');
    await page.click('.picker-item[data-name="Sub"]');
    await until(() => D(() => document.querySelector('.picker-path').textContent.includes('Sub')), 'picker in Sub');
    await page.click('[data-dlg="ok"]');
    await until(async () => (await rpc('files/get_metadata', { path: `${ROOT}/Sub/notes.txt` }).catch(() => null)), 'copied');
    ok('copy via the folder picker');

    // ---------------------------------------------------------------- versions
    await uploadFiles([fx['v2/notes.txt'].path]);
    await page.waitForSelector('[data-dlg="replace"]', { visible: true });
    await page.click('[data-dlg="replace"]');
    await waitUploads(['notes.txt']);
    await D(() => window.__drive.up.clearDone());
    await settle();
    await clickRow('notes.txt');
    await until(() => D(() => document.querySelectorAll('#details .version-list li').length === 2), 'two versions listed');
    await until(() => D(() => document.querySelector('#details .preview-text')?.textContent.includes('VERSION TWO')), 'v2 preview');
    ok('upload with Replace makes a new version (2 listed)');
    await page.click('#details [data-restore-rev]');
    await until(async () => { const r = await rpc('files/list_revisions', { path: `${ROOT}/notes.txt` }); return r.entries.length === 3 && r.entries[0].content_hash === fx['notes.txt'].hash; }, 'restored as a third version');
    const txt = await D(async (p) => (await fetch(`/drive/v1/files/content?path=${encodeURIComponent(p)}`)).text(), `${ROOT}/notes.txt`);
    assert(txt.startsWith('plain text file') && !txt.includes('VERSION TWO'), 'content after restore');
    ok('restore an old version (new rev with the old content)');

    // ---------------------------------------------------------------- trash
    await clickRow('photo.png');
    await page.keyboard.press('Delete');
    await until(async () => !(await rows()).includes('photo.png'), 'deleted row gone');
    await page.click('.nav-item[data-view="trash"]');
    await settle();
    await until(async () => (await rows()).includes('photo.png'), 'in trash');
    await clickRow('photo.png');
    await click('.sel-actions [data-action="restore"]');
    await until(async () => !(await rows()).includes('photo.png'), 'gone from trash');
    await goPath(ROOT);
    assert((await rows()).includes('photo.png'), 'restored row');
    ok('delete (Del key) → trash → restore');

    // ---------------------------------------------------------------- search
    await page.click('#search');
    await page.type('#search', 'renamed');
    await page.keyboard.press('Enter');
    await settle();
    await until(async () => (await rows()).includes('renamed.png'), 'search result');
    assert(await D(() => document.querySelector('#list .row.item .path').textContent.includes('/Sub')), 'search result shows its folder');
    ok('search by name');
    await goPath(ROOT);

    // ---------------------------------------------------------------- keyboard + multi-select
    await clickRow('Sub');
    await page.keyboard.press('ArrowDown');
    await page.keyboard.down('Shift'); await page.keyboard.press('ArrowDown'); await page.keyboard.up('Shift');
    assert((await D(() => window.__drive.S.sel.size)) === 2, 'shift+arrow selects 2');
    await page.keyboard.down('Control'); await page.keyboard.press('a'); await page.keyboard.up('Control');
    const n = (await rows()).length;
    assert((await D(() => window.__drive.S.sel.size)) === n, 'ctrl+a selects all');
    await page.keyboard.press('Escape');
    assert((await D(() => window.__drive.S.sel.size)) === 0, 'escape clears');
    ok('keyboard: arrows, shift-range, ctrl+a, escape');
    await page.click('#layoutBtn');
    await until(() => D(() => document.querySelector('#list').classList.contains('grid')), 'grid layout');
    await page.screenshot({ path: `${SHOTS}/drive-desktop-grid.png` });
    await page.click('#layoutBtn');
    await page.screenshot({ path: `${SHOTS}/drive-desktop-list.png` });
    ok('grid/list toggle');

    // ---------------------------------------------------------------- phone
    console.log('phone');
    await page.setViewport({ width: 390, height: 844, isMobile: true, hasTouch: true, deviceScaleFactor: 2 });
    await goPath(ROOT);
    await settle();
    assert(await D(() => getComputedStyle(document.querySelector('#bottombar')).display !== 'none'), 'bottom bar visible');
    assert(await D(() => document.querySelector('#sidebar').getBoundingClientRect().right <= 0), 'sidebar off-screen');
    assert(await D(() => getComputedStyle(document.querySelector('#details')).display === 'none'), 'no details pane');
    const widths = await D(() => [...document.querySelectorAll('#list .row.item')].map(r => Math.round(r.getBoundingClientRect().width)));
    assert(widths.every(w => w >= 380), `one column (${widths})`);
    ok('phone layout: one column, bottom bar, drawer');
    // long-press selects
    const box = await (await page.$(rowSel('readme.md'))).boundingBox();
    const tx = box.x + box.width / 2, ty = box.y + box.height / 2;
    await page.touchscreen.touchStart(tx, ty); await sleep(700); await page.touchscreen.touchEnd();
    await until(() => D(() => document.body.classList.contains('selecting') && window.__drive.S.sel.size === 1), 'long-press selected');
    assert(await D(() => !document.querySelector('[data-action="delete"].bb').hidden), 'bottom bar shows selection actions');
    await page.screenshot({ path: `${SHOTS}/drive-phone-select.png` });
    ok('long-press selects; bottom bar switches to selection actions');
    await page.tap(rowSel('notes.txt'));
    assert((await D(() => window.__drive.S.sel.size)) === 2, 'tap adds to selection in selection mode');
    await D(() => document.querySelector('#phoneSelect').click());
    assert((await D(() => window.__drive.S.sel.size)) === 0, 'select button clears');
    // tap opens a full-screen viewer, swipe to the next file, swipe down closes
    await page.tap(rowSel('photo.png'));
    await until(() => D(() => !document.querySelector('#viewer').hidden && document.querySelector('#vBody img')?.naturalWidth > 0), 'phone viewer image');
    const vr = await D(() => { const r = document.querySelector('#vBody').getBoundingClientRect(); return { w: r.width, h: r.height, x: r.x, y: r.y }; });
    assert(vr.w >= 380, 'viewer is full width');
    const name0 = await D(() => document.querySelector('#vName').textContent);
    const swipe = async (x0, y0, x1, y1) => {
        await cdp.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x: x0, y: y0 }] });
        for (let k = 1; k <= 6; k++) await cdp.send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: [{ x: x0 + (x1 - x0) * k / 6, y: y0 + (y1 - y0) * k / 6 }] });
        await cdp.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    };
    await swipe(300, 400, 60, 410);
    await until(async () => (await D(() => document.querySelector('#vName').textContent)) !== name0, 'swipe left → next file');
    await page.screenshot({ path: `${SHOTS}/drive-phone-viewer.png` });
    await swipe(320, 400, 330, 640);
    // swipe-down only closes for media; text/pdf scroll instead, so close with the button if needed
    if (!(await D(() => document.querySelector('#viewer').hidden))) await page.tap('#vClose');
    await until(() => D(() => document.querySelector('#viewer').hidden), 'viewer closed');
    ok('tap opens full-screen viewer; swipe moves to the next file');
    await page.screenshot({ path: `${SHOTS}/drive-phone-list.png` });

    const bad = errors.filter(e => !/favicon|ERR_ABORTED|net::ERR_|Failed to load resource/.test(e));
    assert(bad.length === 0, `page errors: ${bad.join(' | ')}`);
    ok('no page errors');

    // the admin UI (same session cookie) links to the Drive app
    if (!MOCK) {
        await page.setViewport({ width: 1280, height: 800 });
        await page.goto(BASE + '/', { waitUntil: 'networkidle0' });
        const link = await page.waitForSelector('a[href="/drive/"]', { timeout: 15000 });
        await link.click();
        await page.waitForSelector('#app:not([hidden])', { timeout: 15000 });
        assert(new URL(page.url()).pathname === '/drive/', 'admin link opens /drive/');
        ok('admin UI sidebar "Drive" link opens the Drive app');
    }
} catch (e) {
    failed = true;
    console.log(e.stack || e.message);
    await page.screenshot({ path: `${SHOTS}/drive-fail.png` }).catch(() => {});
    if (errors.length) console.log('page errors:', errors.join(' | '));
} finally {
    if (process.env.KEEP !== '1') await cleanup();
    await browser.close();
}
console.log(`${failed ? 'FAILED' : 'PASSED'} (${passed} checks)`);
process.exit(failed ? 1 : 0);
