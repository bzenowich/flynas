// Seafile web UI upload + download in a real browser, with a Seahub session
// from seafile-session.mjs. Checks the paths a browser takes when Seafile's
// FILE_SERVER_ROOT is on another origin (FlyNAS forwards the Go fileserver
// on its own port): the cross-origin upload XHR (CORS preflight + POST), a
// download link, and a text file's view page.
//   CHROME=... SEAFILE_URL=http://192.168.25.194:20001/ COOKIES=cookies.json \
//   LIB=seafbench node seafile-webxfer.mjs
import puppeteer from 'puppeteer-core';
import { readFileSync, writeFileSync, mkdtempSync, readdirSync, statSync } from 'fs';
import { createHash, randomBytes } from 'crypto';
import { tmpdir } from 'os';
import { join } from 'path';

const APPURL = (process.env.SEAFILE_URL || '').replace(/\/?$/, '/');
const COOKIES = process.env.COOKIES;
const LIB = process.env.LIB || 'seafbench';
const SIZE = Number(process.env.SIZE || 3 << 20);
if (!APPURL || !COOKIES) { console.error('SEAFILE_URL and COOKIES required'); process.exit(2); }
const log = (m) => console.log(`[${new Date().toISOString().slice(11, 19)}] ${m}`);
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
let failed = 0;
const check = (ok, m) => { log(`${ok ? 'PASS' : 'FAIL'} ${m}`); if (!ok) failed++; };

const dir = mkdtempSync(join(tmpdir(), 'webxfer-'));
const name = `webxfer-${Date.now()}.txt`;
const data = Buffer.from('webxfer test file\n' + randomBytes(Math.floor(SIZE / 2)).toString('hex'));
const sha = createHash('sha256').update(data).digest('hex');
writeFileSync(join(dir, name), data);

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: true, args: ['--no-sandbox'],
});
const page = await browser.newPage();
await page.setViewport({ width: 1400, height: 900 });
await page.setCookie(...JSON.parse(readFileSync(COOKIES, 'utf8')).map(c => ({ ...c, url: APPURL })));
const fsReq = [];
const appHost = new URL(APPURL).host;
page.on('request', r => { const u = new URL(r.url()); if (u.host !== appHost && u.hostname === new URL(APPURL).hostname) fsReq.push(`${r.method()} ${u.host}${u.pathname.slice(0, 40)}`); });
page.on('requestfailed', r => log(`request failed: ${r.method()} ${r.url().slice(0, 80)} ${r.failure()?.errorText}`));
page.on('console', m => { if (m.type() === 'error') log(`console: ${m.text().slice(0, 200)}`); });
page.on('response', r => { const u = new URL(r.url()); if (u.host !== appHost && u.hostname === new URL(APPURL).hostname) log(`  ${r.request().method()} ${u.host}${u.pathname.slice(0, 30)} -> ${r.status()} acao=${r.headers()['access-control-allow-origin'] || '-'}`); });

await page.goto(APPURL, { waitUntil: 'networkidle2' });
const api = (path) => page.evaluate(async (p) => { const r = await fetch(p); return { s: r.status, j: r.headers.get('content-type')?.includes('json') ? await r.json() : await r.text() }; }, path);
const repos = await api('/api2/repos/');
check(repos.s === 200, `signed in (/api2/repos/ ${repos.s})`);
const repo = (repos.j || []).find(r => r.name === LIB);
if (!repo) { log(`no library ${LIB}`); await browser.close(); process.exit(1); }

// Upload through the library page's own uploader (hidden file input).
await page.goto(`${APPURL}library/${repo.id}/${encodeURIComponent(LIB)}/`, { waitUntil: 'networkidle2' });
await sleep(1500);
// Seahub's uploader (resumable.js) input; "Upload Folder" leaves the
// webkitdirectory attribute on it, "Upload Files" takes it off.
const input = await page.$('input.upload-input');
check(!!input, 'upload input found');
await input.evaluate(e => { e.removeAttribute('webkitdirectory'); e.webkitdirectory = false; });
const t0 = Date.now();
await input.uploadFile(join(dir, name));
let up = null;
for (let i = 0; i < 120 && !up; i++) {
    await sleep(1000);
    const d = await api(`/api2/repos/${repo.id}/dir/?p=/`);
    up = (Array.isArray(d.j) ? d.j : []).find(e => e.name === name);
}
check(up && up.size === data.length, `browser upload ${data.length} B -> listed ${up ? up.size : 'missing'} B in ${Date.now() - t0} ms`);
check(fsReq.some(r => r.startsWith('POST')), `upload went to the fileserver origin: ${[...new Set(fsReq)].join(', ') || 'none'}`);
await page.screenshot({ path: join(dir, 'after-upload.png') });

// Download: what the UI's Download does (navigate to the fileserver link).
const link = await api(`/api2/repos/${repo.id}/file/?p=/${encodeURIComponent(name)}`);
check(typeof link.j === 'string' && link.j.includes('/files/'), `download link ${JSON.stringify(link.j).replace(/files\/[^/]+/, 'files/<token>').slice(0, 90)}`);
const cdp = await page.createCDPSession();
const ddir = mkdtempSync(join(dir, 'dl-'));
await cdp.send('Browser.setDownloadBehavior', { behavior: 'allow', downloadPath: ddir });
await page.goto(link.j.replace(/^"|"$/g, '')).catch(() => {});   // a download aborts the navigation
let got = null;
for (let i = 0; i < 60 && !got; i++) {
    await sleep(500);
    const f = readdirSync(ddir).find(n => !n.endsWith('.crdownload'));
    if (f && statSync(join(ddir, f)).size === data.length) got = join(ddir, f);
}
const dsha = got ? createHash('sha256').update(readFileSync(got)).digest('hex') : '';
check(dsha === sha, `browser download ${got ? 'sha256 matches' : 'did not arrive'}`);

// A text file's view page (Seahub may fetch the content from the fileserver).
await page.goto(`${APPURL}lib/${repo.id}/file/${encodeURIComponent(name)}`, { waitUntil: 'networkidle2' });
await sleep(2000);
const body = await page.evaluate(() => document.body.innerText);
check(body.includes('webxfer test file'), 'file view page shows the text');
await page.screenshot({ path: join(dir, 'view.png') });

await page.goto(APPURL, { waitUntil: 'networkidle2' });
const del = await page.evaluate(async (id, n) => {
    const csrf = document.cookie.match(/sfcsrftoken=([^;]+)/)?.[1] || '';
    const r = await fetch(`/api/v2.1/repos/${id}/file/?p=/${encodeURIComponent(n)}`, { method: 'DELETE', headers: { 'X-CSRFToken': csrf } });
    return r.status;
}, repo.id, name);
log(`cleanup delete -> ${del}; screenshots in ${dir}`);
await browser.close();
log(failed ? `${failed} FAILED` : 'all passed');
process.exit(failed ? 1 : 0);
