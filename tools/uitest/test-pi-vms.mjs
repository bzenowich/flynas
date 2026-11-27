// FlyNAS on the Raspberry Pi: app-VM lifecycle through the UI (T8).
//   FLYNAS_URL=https://192.168.25.194 TOTP_SECRET=... CHROME=... node test-pi-vms.mjs
// Turns on the NAT network, installs an app from the catalog (default
// Forgejo) into VM $APP_VM, starts it and waits for the app's port-forward
// (http://<pi>:<20000+id>/) to answer 200. Under TCG the first boot runs
// cloud-init, pulls the container and starts it, which takes tens of minutes.
// Then it checks Stop (port goes dead), Start again (200 again), and Delete,
// unless KEEP=1. Prints the timings from the Install click.
//   APP=Forgejo  APP_VM=forgepi  APP_WAIT_MIN=120  KEEP=0  NAT_OFF=1  RESUME=0
//   APP_CPUS (expected vCPUs; default 4 on an aarch64 host, TCG or NVMM, else the template's)
//   ACCEL (expected host accel, e.g. nvmm or tcg; unchecked when unset)
//   APP_VOLUME (install through the API onto /data/$APP_VOLUME), APP_RAM (MB)
// CLEANUP=1 only stops and deletes $APP_VM through the API, then exits
// (CLEANUP_STOP_ONLY=1: stop it and keep it).
// Screenshots go to $SHOTS (default /tmp/flynas-uitest).
import puppeteer from 'puppeteer-core';
import { createHmac } from 'crypto';
import { mkdirSync } from 'fs';

const SECRET = process.env.TOTP_SECRET;
const BASE = process.env.FLYNAS_URL || 'https://192.168.25.194';
const HOST = new URL(BASE).hostname;
const USER = process.env.FLYNAS_USER || 'admin';
const SHOTS = process.env.SHOTS || '/tmp/flynas-uitest';
const APP = process.env.APP || 'Forgejo';
const VM = process.env.APP_VM || 'forgepi';
const WAIT_MIN = Number(process.env.APP_WAIT_MIN || 120);
const APP_PATH = process.env.APP_PATH || (APP === 'Seafile' ? 'accounts/login/' : '');   // a page that answers 200 when up
const KEEP = process.env.KEEP === '1';
const NAT_OFF = process.env.NAT_OFF !== '0';
const RESUME = process.env.RESUME === '1';
const CLEANUP = process.env.CLEANUP === '1';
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
const t0 = { v: 0 };
const el = () => `${Math.round((Date.now() - t0.v) / 1000)}s`;
const log = (m) => console.log(`[${new Date().toISOString().slice(11, 19)}${t0.v ? ' +' + el() : ''}] ${m}`);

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

async function clickText(page, text, opts) {
    const pos = await findText(page, text, opts);
    if (!pos) throw new Error(`text not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
}

async function clickNthText(page, text, nth) {
    const pos = await page.evaluate((t, n) => {
        const els = [...document.querySelectorAll('div.text')]
            .filter(e => e.textContent.trim() === t);
        if (!els[n]) return null;
        const r = els[n].getBoundingClientRect();
        return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    }, text, nth);
    if (!pos) throw new Error(`text #${nth} not found: ${text}`);
    await page.mouse.click(pos.x, pos.y, { delay: 120 });
}

async function waitFor(page, text, opts, secs = 12) {
    for (let i = 0; i < secs; i++) {
        if (await findText(page, text, opts)) return true;
        await sleep(1000);
    }
    return false;
}

async function clickUntil(page, label, expect, tries = 4) {
    for (let i = 0; i < tries; i++) {
        try { await clickText(page, label); } catch (e) { /* already flipped */ }
        if (await waitFor(page, expect, {}, 6)) return true;
    }
    return false;
}

async function api(page, url, method = 'GET', body) {
    return page.evaluate(async (u, m, b) => {
        const r = await fetch(u, {
            method: m, credentials: 'same-origin',
            headers: b ? { 'Content-Type': 'application/json' } : {},
            body: b ? JSON.stringify(b) : undefined,
        });
        return { status: r.status, data: await r.json().catch(() => null) };
    }, url, method, body);
}

async function vmRow(page) {
    const r = await api(page, '/api/vms');
    const vms = r.data && r.data.vms;   // cjson encodes an empty list as {}
    return (Array.isArray(vms) ? vms : []).find(v => v.name === VM);
}

// Stop waits (in the API) up to 60 s for the guest's ACPI poweroff, and
// stale text can satisfy findText early, so confirm through the API.
async function stopVm(page) {
    await clickText(page, 'Stop');
    for (let i = 0; i < 90; i++) {
        await sleep(1000);
        const v = await vmRow(page);
        if (v && v.status === 'stopped') return true;
    }
    return false;
}

// Node-side HTTP probe of the app's port-forward (what a LAN client sees).
async function httpCode(url) {
    try {
        const r = await fetch(url, { redirect: 'manual', signal: AbortSignal.timeout(8000) });
        return r.status;
    } catch (e) { return 0; }
}

async function waitHttp(url, mins, want = 200) {
    const end = Date.now() + mins * 60000;
    let last = -1, n = 0;
    while (Date.now() < end) {
        const c = await httpCode(url);
        if (c === want) return true;
        if (c !== last || ++n % 20 === 0) { log(`  ${url} -> ${c || 'no answer'}`); last = c; }
        await sleep(15000);
    }
    return false;
}

// Re-login when the session lapses during the long waits.
async function login(page) {
    await page.goto(BASE, { waitUntil: 'networkidle0' });
    await sleep(500);
    await page.keyboard.type(USER);
    await page.keyboard.press('Enter');
    await sleep(800);
    await page.keyboard.type(totp(SECRET));
    await page.keyboard.press('Enter');
    await sleep(1500);
    const r = await api(page, '/api/session');
    if (r.status !== 200 || r.data.username !== USER) throw new Error(`session: ${JSON.stringify(r)}`);
    await page.evaluate(() => { window.__flynasPauseRefresh = true; });
}

async function gotoVMs(page) {
    await clickText(page, 'VMs');
    if (!(await waitFor(page, 'Virtual machines'))) throw new Error('VMs page did not load');
    await sleep(1500);
}

const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--ignore-certificate-errors', '--window-size=1280,900'],
    defaultViewport: { width: 1280, height: 900 },
});
const page = await browser.newPage();
let failed = false;
const times = {};
try {
    await login(page);
    log('login (TOTP): OK');
    if (CLEANUP) {
        const v = await vmRow(page);
        if (v) {
            if (v.status !== 'stopped') log(`stop: ${(await api(page, `/api/vms/${v.id}/stop`, 'POST')).status}`);
            if (process.env.CLEANUP_STOP_ONLY === '1') { await browser.close(); process.exit(0); }
            log(`delete: ${(await api(page, `/api/vms/${v.id}`, 'DELETE')).status}`);
        }
        if (await vmRow(page)) throw new Error(`${VM} still present`);
        log(`CLEANUP: no ${VM}`);
        if (NAT_OFF) {
            await gotoVMs(page);
            if (await findText(page, 'On')) { await clickText(page, 'On'); await sleep(3000); }
            const n = await api(page, '/api/network/vmnet');
            log(`NAT network off: ${n.data && !n.data.enabled ? 'OK' : 'still on'}`);
        }
        await browser.close();
        process.exit(0);
    }
    let r = await api(page, '/api/apps');
    if (!(r.data && r.data.host && r.data.host.available))
        throw new Error(`VM host not available: ${JSON.stringify(r.data && r.data.host)}`);
    log(`VM host: ${JSON.stringify(r.data.host)}`);
    if (process.env.ACCEL && r.data.host.accel !== process.env.ACCEL)
        throw new Error(`host accel is ${r.data.host.accel}, expected ${process.env.ACCEL}`);
    const names = r.data.apps.map(a => a.name).sort((a, b) => a.localeCompare(b));
    // On arm64 (TCG or NVMM) FlyNAS gives app VMs 4 vCPUs (util/vmhost.lua app_cpus);
    // the catalog reports it and install must use it. APP_CPUS overrides.
    const tplApp = r.data.apps.find(a => a.name === APP);
    const wantCpus = Number(process.env.APP_CPUS || (r.data.host.arch === 'aarch64' ? 4 : (tplApp && tplApp.default_cpus)));
    if (tplApp && tplApp.default_cpus !== wantCpus)
        throw new Error(`catalog says ${APP} default_cpus=${tplApp.default_cpus}, expected ${wantCpus}`);
    const idx = names.indexOf(APP);
    if (idx < 0) throw new Error(`catalog has no ${APP}`);
    let vm = await vmRow(page), appUrl;
    if (vm && !RESUME) throw new Error(`a VM named ${VM} already exists; delete it first (or RESUME=1)`);
    if (vm) {
        // RESUME=1: pick up an app VM a previous run installed and started
        // (its install/start times are in that run's log).
        if (vm.status !== 'running') throw new Error(`RESUME: ${VM} is ${vm.status}, not running`);
        appUrl = `http://${HOST}:${20000 + vm.id}/`;
        t0.v = Date.now();
        log(`RESUME: ${VM} (id ${vm.id}) is running; waiting for ${appUrl}`);
    } else {
    // NAT network (flynas0 + dnsmasq + pf NAT): the guest needs it for
    // DHCP and to download the app.
    await gotoVMs(page);
    if (await findText(page, 'Off')) { await clickText(page, 'Off'); await sleep(3000); }
    r = await api(page, '/api/network/vmnet');
    if (!(r.data && r.data.enabled)) throw new Error(`NAT network did not enable: ${JSON.stringify(r)}`);
    log(`NAT network on (uplink ${r.data.uplink}): OK`);

    // Install from the catalog
    await clickText(page, 'Apps');
    if (!(await waitFor(page, 'App catalog'))) throw new Error('apps page did not load');
    await sleep(1000);
    await clickText(page, 'VM name');
    await page.keyboard.type(VM);
    t0.v = Date.now();
    let installed = false;
    if (process.env.APP_VOLUME) {
        // The install form has no volume choice: the API takes one
        // (the helper needs /data/$APP_VOLUME to be a mountpoint).
        const ir = await api(page, `/api/apps/${tplApp.id}/install`, 'POST', {
            name: VM, volume: process.env.APP_VOLUME,
            ...(process.env.APP_RAM ? { ram_mb: Number(process.env.APP_RAM) } : {}),
        });
        if (ir.status !== 200 && ir.status !== 201)
            throw new Error(`API install on ${process.env.APP_VOLUME}: ${ir.status} ${JSON.stringify(ir.data)}`);
        installed = true;
    }
    for (let a = 0; a < 3 && !installed; a++) {
        await clickNthText(page, 'Install', idx);
        installed = await waitFor(page, `${APP} installed`, { prefix: true }, 15);
    }
    if (!installed) throw new Error(`${APP} install produced no confirmation`);
    await page.screenshot({ path: `${SHOTS}/pi-app-installed.png` });
    vm = await vmRow(page);
    if (!vm) throw new Error('installed VM not in /api/vms');
    if (vm.cpus !== wantCpus) throw new Error(`installed VM has ${vm.cpus} vCPU, expected ${wantCpus}`);
    appUrl = `http://${HOST}:${20000 + vm.id}/`;
    times.install = el();
    log(`install: OK (vm id ${vm.id}, ${vm.cpus} vCPU, ${vm.ram_mb} MB, ip ${vm.ip_address}, app ${appUrl})`);

    // Start (first boot: cloud-init provisions the app)
    await gotoVMs(page);
    if (!(await clickUntil(page, 'Start', 'Stop', 5))) throw new Error('VM did not start (no Stop button)');
    vm = await vmRow(page);
    if (!vm || vm.status !== 'running') throw new Error(`status after Start: ${vm && vm.status}`);
    times.start = el();
    log('start: OK (status running)');
    await page.screenshot({ path: `${SHOTS}/pi-app-running.png` });
    }

    if (!(await waitHttp(appUrl + APP_PATH, WAIT_MIN))) throw new Error(`app never answered 200 within ${WAIT_MIN} min`);
    times.first200 = el();
    log(`first HTTP 200 from ${appUrl}: OK`);

    // SSO: the provisioned app should offer the FlyNAS OAuth source, and
    // its redirect must point at this FlyNAS.
    if (APP === 'Forgejo') {
        // The recipe registers the OAuth source only after Forgejo answers
        // HTTP (it runs `forgejo admin auth add-oauth` once the web server
        // is up), so under TCG the link can lag the first 200 by a minute
        // or more.
        let lp = '';
        for (let i = 0; i < 40; i++) {
            lp = await fetch(appUrl + 'user/login').then(x => x.text()).catch(() => '');
            if (/\/user\/oauth2\/flynas/.test(lp)) break;
            await sleep(15000);
        }
        if (!/\/user\/oauth2\/flynas/.test(lp)) throw new Error('Forgejo login page has no "Sign in with flynas" link after 10 min');
        times.oauthLink = el();
        const rr = await fetch(appUrl + 'user/oauth2/flynas', { redirect: 'manual' });
        const loc = rr.headers.get('location') || '';
        let lh = ''; try { lh = new URL(loc).hostname; } catch (e) { /* bad URL */ }
        if (!(rr.status >= 300 && rr.status < 400 && lh === HOST && /authorize/.test(loc)))
            throw new Error(`OAuth redirect: ${rr.status} ${loc}`);
        log(`SSO: Forgejo sends "Sign in with flynas" to ${loc.split('?')[0]}: OK`);
        // Full round trip in the browser, which holds a FlyNAS session:
        // Forgejo -> FlyNAS /authorize -> callback -> Forgejo.
        await login(page);
        // Log the redirect chain, so a failed round trip shows where it broke.
        const hops = [];
        const onResp = (r) => {
            const u = r.url().split('?')[0];
            if (/\/(api\/oidc|user\/oauth2|user\/login|user\/link_account)/.test(u))
                hops.push(`${r.status()} ${u}${r.headers().location ? ' -> ' + r.headers().location.split('?')[0] : ''}`);
        };
        page.on('response', onResp);
        await page.goto(appUrl + 'user/oauth2/flynas', { waitUntil: 'networkidle0', timeout: 120000 }).catch(() => {});
        for (let i = 0; i < 20 && /\/api\/oidc\/authorize/.test(page.url()); i++) await sleep(1500);
        if (/\/user\/link_account/.test(page.url())) {
            await page.evaluate(() => {
                const force = (n, v) => { const e = document.querySelector(`input[name="${n}"]`); if (e) e.value = v; };
                force('user_name', 'flynasadmin'); force('email', 'admin@flynas.local');
                const f = [...document.querySelectorAll('form')]
                    .find(x => /link_account_signup/.test(x.getAttribute('action') || ''));
                if (f) f.submit();
            });
            await page.waitForNavigation({ waitUntil: 'networkidle0', timeout: 120000 }).catch(() => {});
        }
        page.off('response', onResp);
        for (const h of hops) log(`  hop: ${h}`);
        const fin = page.url();
        const signedIn = await page.evaluate(() =>
            !!document.querySelector('a[href="/user/logout"], a[href*="/user/settings"], img.avatar'));
        await page.screenshot({ path: `${SHOTS}/pi-app-sso.png` }).catch(() => {});
        if (!signedIn) throw new Error(`SSO round trip did not sign in (at ${fin})`);
        times.sso = el();
        log(`SSO round trip: signed into Forgejo via FlyNAS (${fin}): OK`);
    }

    // Stop, Start again, 200 again
    await login(page);   // the session may have lapsed during the wait
    await gotoVMs(page);
    if (!(await stopVm(page))) throw new Error('stop did not take');
    vm = await vmRow(page);
    if (vm.status !== 'stopped') throw new Error(`status after Stop: ${vm.status}`);
    if ((await httpCode(appUrl)) === 200) throw new Error('app still answers after Stop');
    times.stop = el();
    log('stop: OK (status stopped, app port dead)');
    const t1 = Date.now();
    if (!(await clickUntil(page, 'Start', 'Stop', 5))) throw new Error('restart did not take');
    if (!(await waitHttp(appUrl + APP_PATH, WAIT_MIN))) throw new Error('app did not come back after restart');
    times.restart200 = `${Math.round((Date.now() - t1) / 1000)}s after Start`;
    log(`restart -> HTTP 200 again: OK (${times.restart200})`);

    if (!KEEP) {
        await login(page);
        await gotoVMs(page);
        if (!(await stopVm(page))) throw new Error('final stop did not take');
        if (!(await waitFor(page, 'Delete', {}, 20))) throw new Error('no Delete button after stop');
        await sleep(800);
        await clickText(page, 'Delete');
        await sleep(500);
        if (!(await findText(page, 'Confirm?'))) throw new Error('delete did not arm');
        await clickText(page, 'Confirm?');
        let gone = false;
        for (let i = 0; i < 15 && !gone; i++) { await sleep(1000); gone = !(await vmRow(page)); }
        if (!gone) throw new Error('VM still present after delete');
        log('delete: OK');
        if (NAT_OFF) {
            await gotoVMs(page);
            if (await findText(page, 'On')) { await clickText(page, 'On'); await sleep(3000); }
            r = await api(page, '/api/network/vmnet');
            log(`NAT network off: ${r.data && !r.data.enabled ? 'OK' : 'still on'}`);
        }
    } else {
        log(`KEEP=1: leaving ${VM} running`);
    }
    log(`TIMES ${JSON.stringify(times)}`);
    log('ALL OK');
} catch (e) {
    failed = true;
    log(`FAIL: ${e.message}  times=${JSON.stringify(times)}`);
    await page.screenshot({ path: `${SHOTS}/pi-vms-fail.png` }).catch(() => {});
} finally {
    await browser.close();
}
process.exit(failed ? 1 : 0);
