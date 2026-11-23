// FlyNAS encrypted-storage unlock test (docs/encryption.md §8.3).
//
// Needs a locked flcrypt array: run ./run-unlock.sh, which builds one on
// the scratch disks vbd1-4, runs this, and tears it down.  UNLOCK_PASS is
// the array passphrase.
//
// Checks: the Storage page shows the "Encrypted storage" card as locked;
// a wrong passphrase is refused with "wrong passphrase" and nothing opens;
// the right one unlocks and mounts (card shows "unlocked"); the API refuses
// a passphrase with a newline (400); five wrong attempts trigger 429.
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { execSync } from 'child_process';

const SECRET = process.env.TOTP_SECRET;
const PASS = process.env.UNLOCK_PASS;
const BASE = `https://localhost:${process.env.FLYNAS_PORT || 19443}`;

function b32decode(s) {
    const A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
    let bits = 0, value = 0, out = [];
    for (const c of s.replace(/=+$/, '')) {
        value = (value << 5) | A.indexOf(c);
        bits += 5;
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

async function clickText(page, text, opts) {
    const pos = await findText(page, text, opts);
    if (!pos) throw new Error(`text not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
}

// fetch from inside the page, so the session cookie goes along
async function api(page, method, url, body) {
    return page.evaluate(async (m, u, b) => {
        const r = await fetch(u, {
            method: m, credentials: 'same-origin',
            headers: b ? { 'Content-Type': 'application/json' } : {},
            body: b ? JSON.stringify(b) : undefined,
        });
        let data = null;
        try { data = await r.json(); } catch (e) { }
        return { status: r.status, data };
    }, method, url, body);
}

// The UI acts on a click a frame later; a click right after the previous
// one (no human is that fast) can be lost, so pause first.
async function typePass(page, text) {
    await sleep(700);
    await clickText(page, 'array passphrase');
    await sleep(200);
    await page.keyboard.type(text, { delay: 20 });
}

if (!SECRET || !PASS) { console.error('TOTP_SECRET and UNLOCK_PASS required'); process.exit(2); }

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors', '--window-size=1280,800'],
    defaultViewport: { width: 1280, height: 800 },
});
const page = await browser.newPage();
// A wasm trap stops the render loop and the page just freezes: fail loudly
let pageError = null;
page.on('pageerror', e => { pageError = e; console.log('  [pageerror]', e.stack || e.message); });
let failed = false;
try {
    await page.goto(BASE, { waitUntil: 'networkidle0' });
    await sleep(500);
    await page.keyboard.type('admin');
    await page.keyboard.press('Enter');
    await sleep(800);
    await page.keyboard.type(totp(SECRET));
    await page.keyboard.press('Enter');
    await sleep(1200);
    console.log('login: OK');

    // API: status
    let r = await api(page, 'GET', '/api/storage/encryption');
    if (r.status !== 200 || r.data.state !== 'locked' || r.data.members !== 4)
        throw new Error(`encryption status: ${r.status} ${JSON.stringify(r.data)}`);
    console.log('GET /api/storage/encryption: locked, 4 members: OK');

    // Locked members are taken, not free (nothing on them is mounted)
    const checkDisks = async (when) => {
        const d = await api(page, 'GET', '/api/disks');
        if (d.status !== 200) throw new Error(`/api/disks ${when}: ${d.status}`);
        const names = d.data.disks.map(x => x.name);
        if (names.some(n => n.startsWith('mapper/'))) throw new Error(`mapper device listed ${when}: ${names}`);
        for (const n of ['vbd1', 'vbd2', 'vbd3', 'vbd4']) {
            const x = d.data.disks.find(y => y.name === n);
            if (!x || x.volume !== 'FLC (encrypted)')
                throw new Error(`${n} ${when}: ${JSON.stringify(x)}`);
        }
    };
    await checkDisks('while locked');
    console.log('members show as "FLC (encrypted)", no mapper devices: OK');

    await clickText(page, 'Storage');
    if (!(await waitText(page, 'Encrypted storage', 20))) throw new Error('no Encrypted storage card');
    if (!(await findText(page, 'locked'))) throw new Error('card does not say locked');
    if (!(await findText(page, '0 of 4 members open', { prefix: false })) &&
        !(await findText(page, 'FLC on /data/flc: 0 of 4', { prefix: true })))
        throw new Error('card detail missing');
    await page.screenshot({ path: '/tmp/flynas-uitest/unlock-1-locked.png' });
    console.log('card shows locked, 0 of 4 open: OK');

    // Unlock with nothing typed
    await clickText(page, 'Unlock');
    if (!(await waitText(page, 'enter the array passphrase', 3))) throw new Error('empty unlock not caught');
    console.log('empty passphrase caught in the UI: OK');

    // Wrong passphrase through the UI (Enter key path)
    await typePass(page, 'definitely wrong');
    const masked = await findText(page, '•'.repeat('definitely wrong'.length));
    if (!masked) throw new Error('passphrase not shown masked');
    if (await findText(page, 'definitely wrong')) throw new Error('passphrase shown in clear');
    await page.keyboard.press('Enter');
    if (!(await waitText(page, 'wrong passphrase', 20))) throw new Error('no wrong-passphrase error');
    if (!(await findText(page, 'locked'))) throw new Error('not locked after a wrong passphrase');
    await page.screenshot({ path: '/tmp/flynas-uitest/unlock-2-wrong.png' });
    console.log('wrong passphrase refused, still locked, field masked: OK');

    // API input validation
    r = await api(page, 'POST', '/api/storage/unlock', { passphrase: PASS + '\nx' });
    if (r.status !== 400) throw new Error(`newline passphrase: ${r.status}`);
    r = await api(page, 'POST', '/api/storage/unlock', {});
    if (r.status !== 400) throw new Error(`missing passphrase: ${r.status}`);
    console.log('API rejects newline / missing passphrase (400): OK');

    // Right passphrase through the button
    await typePass(page, PASS);
    await clickText(page, 'Unlock');
    if (!(await waitText(page, 'unlocked', 60))) throw new Error('card never showed unlocked');
    if (!(await findText(page, 'FLC on /data/flc: 4 of 4 members open'))) throw new Error('unlocked detail wrong');
    if (await findText(page, 'array passphrase')) throw new Error('passphrase box still shown');
    await page.screenshot({ path: '/tmp/flynas-uitest/unlock-3-unlocked.png' });
    r = await api(page, 'GET', '/api/storage/encryption');
    if (r.data.state !== 'unlocked' || !r.data.mounted) throw new Error(`after unlock: ${JSON.stringify(r.data)}`);
    console.log('right passphrase: unlocked and mounted: OK');
    await checkDisks('after unlock');
    console.log('after unlock: members still "FLC (encrypted)", no mapper devices: OK');

    // Already unlocked: another unlock is a no-op success
    r = await api(page, 'POST', '/api/storage/unlock', { passphrase: 'anything' });
    if (r.status !== 200) throw new Error(`unlock when unlocked: ${r.status} ${JSON.stringify(r.data)}`);
    console.log('unlock while unlocked: 200 no-op: OK');

    // Rate limit: the success above reset the counter.  Lock the array
    // again, then 5 failures make the 6th attempt 429.
    execSync(`${process.env.FLYNAS_SSH} sh`, {
        input: 'service flcrypt onestop >/dev/null 2>&1\n', stdio: ['pipe', 'inherit', 'inherit'] });
    r = await api(page, 'GET', '/api/storage/encryption');
    if (r.data.state !== 'locked') throw new Error(`relock: ${JSON.stringify(r.data)}`);
    const codes = [];
    for (let i = 0; i < 6; i++) {
        r = await api(page, 'POST', '/api/storage/unlock', { passphrase: 'wrong ' + i });
        codes.push(r.status);
    }
    if (codes.slice(0, 5).some(c => c !== 403) || codes[5] !== 429)
        throw new Error(`rate limit codes: ${codes}`);
    r = await api(page, 'POST', '/api/storage/unlock', { passphrase: PASS });
    if (r.status !== 429) throw new Error(`right passphrase while limited: ${r.status}`);
    console.log(`rate limit: 5 x 403 then 429 (even for the right passphrase): OK`);
    if (pageError) throw new Error(`page error: ${pageError.message}`);
} catch (e) {
    failed = true;
    console.error('FAIL:', e.message || e);
    await page.screenshot({ path: '/tmp/flynas-uitest/unlock-fail.png' }).catch(() => {});
} finally {
    await browser.close();
}
process.exit(failed ? 1 : 0);
