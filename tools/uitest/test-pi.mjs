// FlyNAS on the Raspberry Pi: read-only UI smoke test.
//   FLYNAS_URL=https://192.168.25.194 TOTP_SECRET=... CHROME=... node test-pi.mjs
// Logs in (TOTP), then checks that Dashboard, Storage and Network render
// with the Pi's real hardware: four USB disks with sizes, the SD card as
// the system disk, genet0.  Changes nothing: volume create would take the
// whole disks, and the RAID6 suite's 16 GB s1 slices live on them.
// Screenshots go to $SHOTS (default /tmp/flynas-uitest).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { mkdirSync } from 'fs';

const SECRET = process.env.TOTP_SECRET;
const BASE = process.env.FLYNAS_URL || 'https://192.168.25.194';
const USER = process.env.FLYNAS_USER || 'admin';
const SHOTS = process.env.SHOTS || '/tmp/flynas-uitest';
const DISKS = (process.env.PI_DISKS || 'da0 da1 da2 da3').split(' ');
mkdirSync(SHOTS, { recursive: true });

function b32decode(s) {
    const A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
    let bits = 0, value = 0; const out = [];
    for (const c of s.replace(/=+$/, '').toUpperCase()) {
        value = (value << 5) | A.indexOf(c); bits += 5;
        if (bits >= 8) { out.push((value >>> (bits - 8)) & 0xff); bits -= 8; }
    }
    return Buffer.from(out);
}

function totp(secret) {
    const t = Math.floor(Date.now() / 1000 / 30);
    const msg = Buffer.alloc(8);
    msg.writeBigUInt64BE(BigInt(t));
    const h = createHmac('sha1', b32decode(secret)).update(msg).digest();
    const o = h[19] & 15;
    return String((h.readUInt32BE(o) & 0x7fffffff) % 1000000).padStart(6, '0');
}

const sleep = (ms) => new Promise(r => setTimeout(r, ms));

async function findText(page, text, { prefix = false } = {}) {
    return page.evaluate((t, pre) => {
        for (const el of document.querySelectorAll('div.text')) {
            const c = el.textContent.trim();
            if (pre ? c.startsWith(t) : c === t) {
                const r = el.getBoundingClientRect();
                return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
            }
        }
        return null;
    }, text, prefix);
}

async function waitText(page, text, secs, opts) {
    for (let i = 0; i < secs * 2; i++) {
        if (await findText(page, text, opts)) return true;
        await sleep(500);
    }
    return false;
}

async function clickText(page, text) {
    const pos = await findText(page, text);
    if (!pos) throw new Error(`text not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
}

async function api(page, url) {
    return page.evaluate(async (u) => {
        const r = await fetch(u, { credentials: 'same-origin' });
        return { status: r.status, data: await r.json().catch(() => null) };
    }, url);
}

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors', '--window-size=1280,800'],
    defaultViewport: { width: 1280, height: 800 },
});
const page = await browser.newPage();
let failed = false;
try {
    await page.goto(BASE, { waitUntil: 'networkidle0' });
    await sleep(500);
    await page.keyboard.type(USER);
    await page.keyboard.press('Enter');
    await sleep(800);
    await page.keyboard.type(totp(SECRET));
    await page.keyboard.press('Enter');
    await sleep(1500);
    let r = await api(page, '/api/session');
    if (r.status !== 200 || r.data.username !== USER) throw new Error(`session: ${JSON.stringify(r)}`);
    await page.evaluate(() => { window.__flynasPauseRefresh = true; });
    console.log('login (TOTP): OK');

    if (!(await waitText(page, 'Dashboard', 10))) throw new Error('dashboard did not render');
    await sleep(1500);
    await page.screenshot({ path: `${SHOTS}/pi-dashboard.png` });
    r = await api(page, '/api/dashboard/system');
    if (!/arm64/.test(r.data.version)) throw new Error(`system: ${JSON.stringify(r.data)}`);
    console.log(`dashboard renders (${r.data.version.split('\n')[0]}): OK`);

    await clickText(page, 'Storage');
    // /api/disks asks the helper per disk; USB disks make it a couple of s
    for (const d of DISKS)
        if (!(await waitText(page, d, 20))) throw new Error(`storage page missing disk ${d}`);
    if (!(await findText(page, 'system'))) throw new Error('system disk tag missing');
    await page.screenshot({ path: `${SHOTS}/pi-storage.png` });
    r = await api(page, '/api/disks');
    const byName = Object.fromEntries(r.data.disks.map(d => [d.name, d]));
    for (const d of DISKS)
        if (!(byName[d] && byName[d].size_bytes > 1e10)) throw new Error(`${d}: ${JSON.stringify(byName[d])}`);
    if (!(byName.mmcsd0 && byName.mmcsd0.system)) throw new Error(`mmcsd0: ${JSON.stringify(byName.mmcsd0)}`);
    console.log(`storage lists ${DISKS.join(' ')} with sizes, mmcsd0 as system: OK`);

    await clickText(page, 'Network');
    if (!(await waitText(page, 'genet0', 10, { prefix: true }))) throw new Error('network page: no genet0');
    await page.screenshot({ path: `${SHOTS}/pi-network.png` });
    console.log('network page shows genet0: OK');
} catch (e) {
    failed = true;
    console.log(`FAIL: ${e.message}`);
    await page.screenshot({ path: `${SHOTS}/pi-fail.png` }).catch(() => {});
} finally {
    await browser.close();
}
process.exit(failed ? 1 : 0);
