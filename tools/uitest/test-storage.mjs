// FlyNAS Storage page UI test: verify volume display, two-click
// delete, disk selection + volume create, scrub, auto-scrub toggle.
// Volumes are one disk or RAID6 over 4+: a 2-disk pick is refused, and
// the 4-disk volume must really be RAID6 (hammer2 raid status).
// Then member state (degrade, re-add) and an encrypted volume on the
// same disks (create with passphrase, recovery key, unlock, delete).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { execSync } from 'child_process';

const SECRET = process.env.TOTP_SECRET;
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

// last: the last match (a disk row, when a volume row shows the same name)
async function findText(page, text, { prefix = false, last = false } = {}) {
    return page.evaluate((t, pre, lst) => {
        let hit = null;
        for (const el of document.querySelectorAll('div.text')) {
            const c = el.textContent.trim();
            if (pre ? c.startsWith(t) : c === t) {
                const r = el.getBoundingClientRect();
                hit = { x: r.x + r.width / 2, y: r.y + r.height / 2 };
                if (!lst) break;
            }
        }
        return hit;
    }, text, prefix, last);
}

// fetch from inside the page, so the session cookie goes along
async function api(page, method, url) {
    return page.evaluate(async (m, u) => {
        const r = await fetch(u, { method: m, credentials: 'same-origin' });
        let data = null;
        try { data = await r.json(); } catch (e) { }
        return { status: r.status, data };
    }, method, url);
}

const selectedCount = (page) => page.evaluate(() =>
    [...document.querySelectorAll('div.text')].filter(e => e.textContent.trim() === '[x]').length);

async function clickText(page, text, opts) {
    const pos = await findText(page, text, opts);
    if (!pos) throw new Error(`text not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
}

// Click the row element to the left of a text label (e.g. a disk's
// checkbox cell): just click slightly left of the label.
async function waitText(page, text, secs) {
    for (let i = 0; i < secs * 2; i++) {
        if (await findText(page, text)) return true;
        await sleep(500);
    }
    return false;
}

async function clickRowOf(page, text) {
    const pos = await findText(page, text, { last: true });
    if (!pos) throw new Error(`row not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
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
    await page.keyboard.type('admin');
    await page.keyboard.press('Enter');
    await sleep(800);
    await page.keyboard.type(totp(SECRET));
    await page.keyboard.press('Enter');
    await sleep(1200);
    console.log('login: OK');

    await clickText(page, 'Storage');
    // /api/disks shells out to smartctl per disk; loading can be slow
    let loaded = false;
    for (let i = 0; i < 15 && !loaded; i++) {
        await sleep(1000);
        loaded = !!(await findText(page, 'vbd0'));
    }
    if (!loaded) throw new Error('storage page did not load');
    await page.screenshot({ path: '/tmp/flynas-uitest/storage-1.png' });

    for (const t of ['Volumes', 'Disks', 'tank']) {
        if (!(await findText(page, t))) throw new Error(`storage page missing: ${t}`);
    }
    let r = await api(page, 'GET', '/api/volumes');
    const tank = (r.data.volumes || []).find(v => v.name === 'tank');
    if (!tank || tank.disks.length !== 1) throw new Error(`tank: ${JSON.stringify(tank)}`);
    if (!(await findText(page, 'system'))) throw new Error('system disk tag missing');
    console.log('storage page renders volumes + disks: OK');

    // Scrub now
    await clickText(page, 'Scrub now');
    await sleep(2500);

    // Auto-scrub toggle: flip whatever the current state is
    const wasOn = !!(await findText(page, 'Auto-scrub on'));
    await clickText(page, wasOn ? 'Auto-scrub on' : 'Auto-scrub off');
    await sleep(1500);
    if (!(await findText(page, wasOn ? 'Auto-scrub off' : 'Auto-scrub on')))
        throw new Error('auto-scrub did not toggle');
    console.log('scrub + auto-scrub toggle: OK');

    const typeName = async (name) => {
        const input = await findText(page, 'volume name');
        if (!input) throw new Error('volume name field not found');
        await page.mouse.click(input.x, input.y, { delay: 120 });
        await sleep(200);
        await page.keyboard.type(name);
    };

    // Two disks: no redundancy, refused before anything is formatted
    await clickRowOf(page, 'vbd2');
    await sleep(300);
    await clickRowOf(page, 'vbd3');
    await sleep(300);
    if (await selectedCount(page) !== 2) throw new Error('expected 2 selected disks');
    await typeName('pair');
    await clickText(page, 'Create');
    await sleep(800);
    if (!(await findText(page, 'RAID6 needs at least 4 disks (or use a single disk)')))
        throw new Error('2-disk volume not refused');
    r = await api(page, 'GET', '/api/volumes');
    if ((r.data.volumes || []).some(v => v.name === 'pair')) throw new Error('pair was created');
    console.log('2-disk volume refused: OK');
    // unselect them again (the name is still typed)
    await clickRowOf(page, 'vbd2');
    await sleep(300);
    await clickRowOf(page, 'vbd3');
    await sleep(300);

    // Two-click delete on tank (the only volume)
    const del = await findText(page, 'Delete');
    if (!del) throw new Error('Delete button not found');
    await page.mouse.click(del.x, del.y, { delay: 120 });
    await sleep(500);
    if (!(await findText(page, 'Confirm?'))) throw new Error('delete did not arm');
    await clickText(page, 'Confirm?');
    let gone = false;
    for (let i = 0; i < 10 && !gone; i++) {
        await sleep(1000);
        gone = !(await findText(page, 'tank'));
    }
    if (!gone) throw new Error('tank still present after delete');
    console.log('two-click volume delete: OK');

    // Four disks: RAID6
    for (const d of ['vbd1', 'vbd2', 'vbd3', 'vbd4']) {
        await clickRowOf(page, d);
        await sleep(300);
    }
    if (await selectedCount(page) !== 4) throw new Error(`expected 4 selected disks, got ${await selectedCount(page)}`);
    // the refused attempt left 'pair' typed in: clear it
    // (a focused field shows no 'volume name' placeholder: type straight in)
    const input = await findText(page, 'pair') || await findText(page, 'volume name');
    if (!input) throw new Error('volume name field not found');
    await page.mouse.click(input.x, input.y, { delay: 120 });
    await sleep(200);
    for (let i = 0; i < 4; i++) await page.keyboard.press('Backspace');
    await page.keyboard.type('pool');
    await sleep(300);
    await clickText(page, 'Create');
    // newfs + mount can take anywhere from a few seconds to ~20s
    let created = false;
    for (let i = 0; i < 20 && !created; i++) {
        await sleep(2000);
        created = !!(await findText(page, 'RAID6: vbd1, vbd2, vbd3, vbd4'));
    }
    if (!created) throw new Error('pool missing after create (want "RAID6: vbd1, vbd2, vbd3, vbd4")');
    if (!(await findText(page, 'pool'))) throw new Error('pool volume name missing');
    r = await api(page, 'GET', '/api/volumes');
    const pool = (r.data.volumes || []).find(v => v.name === 'pool');
    if (!pool || pool.raid !== 'raid6' || !pool.mounted) throw new Error(`pool: ${JSON.stringify(pool)}`);
    // on disk, not just in the DB
    const st = execSync(`${process.env.FLYNAS_SSH} sh`,
        { input: 'hammer2 -s /data/pool raid status 2>&1\n' }).toString();
    if (!/ndisks:\s+4/.test(st)) throw new Error(`hammer2 raid status: ${st}`);
    console.log('create 4-disk RAID6 volume via UI (hammer2 raid status: 4 disks): OK');

    // Member state: all four online
    for (const t of ['All 4 disks online', 'online']) {
        if (!(await findText(page, t))) throw new Error(`member view missing: ${t}`);
    }
    if ((pool.members || []).length !== 4 || pool.members.some(m => m.state !== 'ONLINE'))
        throw new Error(`pool members: ${JSON.stringify(pool.members)}`);
    console.log('RAID6 member state: 4 online: OK');

    // Degrade it: remount without vbd4, as a boot with vbd4 missing would
    execSync(`${process.env.FLYNAS_SSH} sh`, { input:
        'umount /data/pool && mount -t hammer2 /dev/vbd1:/dev/vbd2:/dev/vbd3@pool /data/pool\n' });
    // auto-refresh is paused: leave the page and come back to reload it
    await clickText(page, 'Accounts');
    await sleep(1000);
    await clickText(page, 'Storage');
    let degraded = false;
    for (let i = 0; i < 10 && !degraded; i++) {
        await sleep(1000);
        degraded = !!(await findText(page, 'Degraded: 1 of 4 disks failed (survives one more failure)'));
    }
    if (!degraded) throw new Error('degraded state not shown');
    if (!(await findText(page, 'FAILED: attached, needs re-add'))) throw new Error('failed member not shown');
    r = await api(page, 'GET', '/api/volumes');
    const m4 = (r.data.volumes.find(v => v.name === 'pool').members || [])
        .find(m => m.state === 'FAILED');
    if (!m4 || m4.slot !== 'missing' || m4.device !== '/dev/vbd4' || !m4.readd)
        throw new Error(`failed member: ${JSON.stringify(m4)}`);
    await page.screenshot({ path: '/tmp/flynas-uitest/storage-3-degraded.png' });
    console.log('remount without vbd4: degraded, vbd4 offered for re-add: OK');

    // Re-add through the UI: a 4 GB scratch array resilvers in seconds
    await clickText(page, 'Re-add');
    let healed = false;
    for (let i = 0; i < 30 && !healed; i++) {
        await sleep(2000);
        healed = !!(await findText(page, 'All 4 disks online'));
    }
    if (!healed) throw new Error('not back to 4 online after re-add');
    r = await api(page, 'GET', '/api/volumes');
    const back = r.data.volumes.find(v => v.name === 'pool');
    if (back.members.some(m => m.state !== 'ONLINE' || m.slot !== m.device))
        throw new Error(`after re-add: ${JSON.stringify(back.members)}`);
    console.log('Re-add: resilvered, 4 online: OK');

    // Encrypted volume: delete pool, make the same disks an encrypted 'vault'
    const twoClickDelete = async (name) => {
        await clickText(page, 'Delete');
        await sleep(500);
        await clickText(page, 'Confirm?');
        for (let i = 0; i < 15; i++) {
            await sleep(1000);
            r = await api(page, 'GET', '/api/volumes');
            if (!(Array.isArray(r.data.volumes) && r.data.volumes.some(v => v.name === name))) return;
        }
        throw new Error(`${name} still present after delete`);
    };
    await twoClickDelete('pool');
    await sleep(1000);
    for (const d of ['vbd1', 'vbd2', 'vbd3', 'vbd4']) {
        await clickRowOf(page, d);
        await sleep(300);
    }
    if (await selectedCount(page) !== 4) throw new Error('expected 4 selected disks for vault');
    await typeName('vault');
    await sleep(300);
    await clickText(page, 'Encrypt (RAID6, 4+ disks)');
    if (!(await waitText(page, 'passphrase (16+ characters)', 5))) throw new Error('no passphrase field after Encrypt');
    const PASS = 'correct horse battery staple';
    const typeInto = async (label, text) => {
        await sleep(500);
        await clickText(page, label);
        await sleep(200);
        await page.keyboard.type(text, { delay: 20 });
    };
    await typeInto('passphrase (16+ characters)', PASS);
    await typeInto('repeat passphrase', PASS + 'x');
    await sleep(300);
    if (await findText(page, PASS)) throw new Error('passphrase shown in clear');
    if (!(await findText(page, '•'.repeat(PASS.length)))) throw new Error('passphrase not shown masked');
    await clickText(page, 'Create');
    if (!(await waitText(page, 'the passphrases do not match', 5))) throw new Error('mismatch not caught');
    // fix the second one: Backspace in it
    await sleep(500);
    await clickText(page, '•'.repeat(PASS.length + 1));
    await sleep(200);
    await page.keyboard.press('Backspace');
    await sleep(300);
    await clickText(page, 'Create');
    // format (1 s KDF per member and slot) + open + newfs + mount
    if (!(await waitText(page, 'Recovery key', 90))) throw new Error('no recovery key card after encrypted create');
    const rkey = await page.evaluate(() => {
        for (const el of document.querySelectorAll('div.text')) {
            const t = el.textContent.trim();
            if (/^[A-Z2-7]{4}(-[A-Z2-7]{4}){7}$/.test(t)) return t;
        }
        return null;
    });
    if (!rkey) throw new Error('recovery key not shown');
    await page.screenshot({ path: '/tmp/flynas-uitest/storage-4-recovery.png' });
    r = await api(page, 'GET', '/api/volumes');
    const vault = (r.data.volumes || []).find(v => v.name === 'vault');
    if (!vault || vault.raid !== 'raid6' || vault.encrypted !== 1 || !vault.mounted)
        throw new Error(`vault: ${JSON.stringify(vault)}`);
    if (JSON.stringify(r.data).includes(rkey)) throw new Error('recovery key in the volume list');
    r = await api(page, 'GET', '/api/storage/encryption');
    if (r.data.state !== 'unlocked' || !r.data.mounted || r.data.members !== 4 || r.data.label !== 'vault')
        throw new Error(`encryption after create: ${JSON.stringify(r.data)}`);
    if (!(await findText(page, 'Encrypted storage'))) throw new Error('no Encrypted storage card');
    if (await findText(page, 'Encrypt (RAID6, 4+ disks)')) throw new Error('Encrypt still offered with an array configured');
    console.log(`create encrypted RAID6 volume via UI (mismatch caught, masked, recovery key shown once): OK`);

    // The recovery key opens it, and the passphrase does
    const sh = (cmd) => execSync(`${process.env.FLYNAS_SSH} sh`, { input: cmd + '\n' }).toString();
    sh('service flcrypt onestop >/dev/null');
    const rk = sh(`echo '${rkey}' | service flcrypt oneunlock >/dev/null; echo rc=$?`);
    if (!/rc=0/.test(rk)) throw new Error(`recovery key unlock: ${rk}`);
    sh('service flcrypt onestop >/dev/null');
    const pk = sh(`echo '${PASS}' | service flcrypt oneunlock >/dev/null; echo rc=$?; mount | grep -c ' /data/vault '`);
    if (!/rc=0\s+1/.test(pk)) throw new Error(`passphrase unlock: ${pk}`);
    console.log('recovery key and passphrase both unlock it: OK');

    await clickText(page, 'I have written it down');
    await sleep(800);
    if (await findText(page, rkey)) throw new Error('recovery key still shown after dismiss');
    await twoClickDelete('vault');
    const left = sh('c=0; [ -e /etc/rc.conf.d/flcrypt ] && c=1; echo conf=$c ' +
        'maps=$(ls /dev/mapper | grep -c h2c) enable=$(grep -c flcrypt_enable /etc/rc.conf)').trim();
    if (left !== 'conf=0 maps=0 enable=0') throw new Error(`after deleting vault: ${left}`);
    r = await api(page, 'GET', '/api/disks');
    for (const n of ['vbd1', 'vbd2', 'vbd3', 'vbd4']) {
        const x = r.data.disks.find(y => y.name === n);
        if (!x || x.volume) throw new Error(`${n} not free after deleting vault: ${JSON.stringify(x)}`);
    }
    console.log('delete encrypted volume: closed, config gone, disks free: OK');

    await page.screenshot({ path: '/tmp/flynas-uitest/storage-2.png' });
    console.log('ALL OK');
} catch (err) {
    failed = true;
    console.error('FAIL:', err.message);
    await page.screenshot({ path: '/tmp/flynas-uitest/fail.png' });
}
await browser.close();
process.exit(failed ? 1 : 0);
