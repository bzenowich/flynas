// Sign into a FlyNAS-provisioned Seafile through FlyNAS SSO and save the
// Seahub session cookies, for API clients (tools/seafbench/seafload.py).
//   FLYNAS_URL=https://192.168.25.194 TOTP_SECRET=... CHROME=... \
//   SEAFILE_URL=http://192.168.25.194:20001/ OUT=cookies.json node seafile-session.mjs
// Also the Seafile SSO check: Seahub /oauth/login/ -> FlyNAS /authorize ->
// Seahub /oauth/callback/ -> signed in (/api2/account/info/ answers 200).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { writeFileSync } from 'fs';

const SECRET = process.env.TOTP_SECRET;
const BASE = process.env.FLYNAS_URL || 'https://192.168.25.194';
const APPURL = process.env.SEAFILE_URL;
const OUT = process.env.OUT || 'seafile-cookies.json';
const USER = process.env.FLYNAS_USER || 'admin';
if (!SECRET || !APPURL) { console.error('TOTP_SECRET and SEAFILE_URL required'); process.exit(2); }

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
const log = (m) => console.log(`[${new Date().toISOString().slice(11, 19)}] ${m}`);

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors'],
});
const page = await browser.newPage();
let rc = 0;
try {
    await page.goto(BASE, { waitUntil: 'networkidle0' });
    await sleep(500);
    await page.keyboard.type(USER);
    await page.keyboard.press('Enter');
    await sleep(800);
    await page.keyboard.type(totp(SECRET));
    await page.keyboard.press('Enter');
    await sleep(1500);
    log('FlyNAS login: OK');

    const hops = [];
    page.on('response', (r) => {
        const u = r.url().split('?')[0];
        if (/\/(api\/oidc|oauth)\//.test(u))
            hops.push(`${r.status()} ${u}${r.headers().location ? ' -> ' + r.headers().location.split('?')[0] : ''}`);
    });
    await page.goto(APPURL + 'oauth/login/', { waitUntil: 'networkidle0', timeout: 120000 }).catch(() => {});
    for (let i = 0; i < 20 && /\/api\/oidc\/authorize/.test(page.url()); i++) await sleep(1500);
    for (const h of hops) log(`  hop: ${h}`);
    const info = await page.evaluate(async () => {
        const r = await fetch('/api2/account/info/', { credentials: 'same-origin' });
        return { status: r.status, body: await r.text() };
    });
    if (info.status !== 200) throw new Error(`not signed into Seafile (at ${page.url()}): ${info.status} ${info.body.slice(0, 200)}`);
    log(`SSO: signed into Seafile via FlyNAS: ${info.body.slice(0, 160)}`);
    const cookies = await page.cookies(APPURL);
    writeFileSync(OUT, JSON.stringify(cookies, null, 1));
    log(`cookies: ${cookies.map(c => c.name).join(', ')} -> ${OUT}`);
} catch (e) {
    log(`FAIL: ${e.message}`);
    await page.screenshot({ path: OUT + '.png' }).catch(() => {});
    rc = 1;
}
await browser.close();
process.exit(rc);
