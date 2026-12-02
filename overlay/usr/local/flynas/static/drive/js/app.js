// FlyNAS Drive web UI (storage-design.md §7): file browser over /drive/v1
// (docs/drive-api.md). Plain DOM, no framework. Desktop: list/grid,
// multi-select, keyboard, drag and drop, details pane. Phone: one column,
// bottom bar, long-press select, full-screen swipe viewer.
import * as api from './api.js';
import * as up from './upload.js';
import * as idb from './idb.js';
import { renderPreview, kindOf } from './preview.js';

// ------------------------------------------------------------ helpers
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
function h(tag, attrs = {}, ...kids) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
        if (v == null || v === false) continue;
        if (k === 'class') e.className = v;
        else if (k === 'text') e.textContent = v;
        else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
        else if (k === 'dataset') Object.assign(e.dataset, v);
        else e.setAttribute(k, v === true ? '' : v);
    }
    for (const k of kids.flat()) if (k != null && k !== false) e.append(k.nodeType ? k : document.createTextNode(k));
    return e;
}
const ICONS = {
    folder: 'M3 6a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z',
    file: 'M6 2h8l6 6v12a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2zm7 1.5V9h5.5',
    upload: 'M12 16V4m0 0l-5 5m5-5l5 5M4 20h16',
    download: 'M12 4v12m0 0l-5-5m5 5l5-5M4 20h16',
    newfolder: 'M3 6a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2zM12 10v6m-3-3h6',
    trash: 'M4 7h16M9 7V4h6v3m-8 0l1 13h8l1-13',
    restore: 'M4 12a8 8 0 1 0 3-6.3M4 4v5h5',
    move: 'M5 12h14m0 0l-5-5m5 5l-5 5',
    copy: 'M8 8h11v11H8zM5 16V5h11',
    rename: 'M4 20h4L19 9l-4-4L4 16zM14 6l4 4',
    close: 'M6 6l12 12M18 6L6 18',
    grid: 'M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z',
    list: 'M4 6h16M4 12h16M4 18h16',
    search: 'M11 4a7 7 0 1 0 0 14a7 7 0 0 0 0-14zm9 16l-4.5-4.5',
    menu: 'M4 6h16M4 12h16M4 18h16',
    info: 'M12 4a8 8 0 1 0 0 16a8 8 0 0 0 0-16zm0 7v5m0-8v.5',
    left: 'M15 5l-7 7l7 7', right: 'M9 5l7 7l-7 7',
    pause: 'M8 5v14M16 5v14', play: 'M7 5l12 7l-12 7z',
    more: 'M12 5v.5M12 12v.5M12 19v.5',
    history: 'M12 7v5l3 2M4 12a8 8 0 1 0 2.3-5.6M4 4v4h4',
    check: 'M5 12l5 5l9-10',
    drive: 'M3 15l4-10h10l4 10v4H3zm0 0h18',
};
function icon(name, cls = 'ic') {
    const s = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    s.setAttribute('viewBox', '0 0 24 24'); s.setAttribute('class', cls); s.setAttribute('aria-hidden', 'true');
    const p = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    p.setAttribute('d', ICONS[name]);
    s.append(p);
    return s;
}
const joinPath = (dir, name) => (dir === '/' ? '' : dir) + '/' + name;
const parentPath = (p) => p === '/' ? '/' : (p.slice(0, p.lastIndexOf('/')) || '/');
function fmtSize(n) {
    if (n == null) return '';
    if (n < 1024) return `${n} B`;
    const u = ['KB', 'MB', 'GB', 'TB']; let i = -1;
    do { n /= 1024; i++; } while (n >= 1024 && i < u.length - 1);
    return `${n < 10 ? n.toFixed(1) : Math.round(n)} ${u[i]}`;
}
function fmtTime(ms) {
    if (!ms) return '';
    const d = new Date(ms), now = new Date();
    if (d.toDateString() === now.toDateString()) return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    return d.toLocaleDateString([], { year: d.getFullYear() === now.getFullYear() ? undefined : 'numeric', month: 'short', day: 'numeric' });
}
const isPhone = () => matchMedia('(max-width: 720px)').matches;
const extOf = (n) => { const i = n.lastIndexOf('.'); return i > 0 ? n.slice(i + 1).toLowerCase().slice(0, 4) : ''; };

let toastTimer;
function toast(msg, kind = '') {
    const t = $('#toast');
    t.textContent = msg; t.className = `toast show ${kind}`;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { t.className = 'toast'; }, kind === 'error' ? 6000 : 3000);
}
function errMsg(e) {
    const m = { conflict: 'An item with that name already exists.', not_found: 'Not found (it may have been moved or deleted).',
        invalid_name: 'That name is not allowed.', cycle: 'A folder cannot be moved into itself.', quota_exceeded: 'Your storage quota is full.',
        rev_mismatch: 'The file changed on the server.', network: 'Network error.', unauthorized: 'Your session ended. Log in again.' };
    return m[e.tag] || e.message || String(e);
}
async function guard(p, okMsg) {
    try { const r = await p; if (okMsg) toast(okMsg); return r; }
    catch (e) { if (e.tag === 'unauthorized') return showLogin(); toast(errMsg(e), 'error'); throw e; }
}

// ------------------------------------------------------------ state
const S = {
    view: 'files',             // files | trash | search
    path: '/', folder: null,   // current folder entry
    entries: [], byId: new Map(),
    sel: new Set(), anchor: -1, focus: -1,
    layout: localStorage.getItem('drive.layout') || 'list',
    sort: JSON.parse(localStorage.getItem('drive.sort') || '{"key":"name","dir":1}'),
    query: '', details: localStorage.getItem('drive.details') !== '0',
    cursor: null, poll: null, clipboard: null, loadSeq: 0,
};

// ------------------------------------------------------------ login
function showLogin(msg) {
    $('#app').hidden = true;
    const box = $('#login');
    box.hidden = false;
    const form = $('#loginForm');
    const user = $('#loginUser'), code = $('#loginCode'), err = $('#loginErr');
    err.textContent = msg || '';
    code.parentElement.hidden = true;
    user.parentElement.hidden = false;
    let token = null;
    user.focus();
    form.onsubmit = async (ev) => {
        ev.preventDefault();
        err.textContent = '';
        try {
            if (!token) {
                const r = await api.login(user.value.trim());
                token = r.login_token;
                user.parentElement.hidden = true;
                code.parentElement.hidden = false;
                $('#loginHint').textContent = r.auth_method === 'email' ? 'Enter the code we emailed you.' : 'Enter the code from your authenticator app.';
                code.value = '';
                code.focus();
            } else {
                await api.loginVerify(token, code.value.trim());
                box.hidden = true;
                start();
            }
        } catch (e) {
            err.textContent = e.message || 'Login failed';
            if (token) { code.select(); }
        }
    };
}

// ------------------------------------------------------------ routing
function routeFromHash() {
    const hs = location.hash.slice(1);
    if (hs === 'trash') return { view: 'trash' };
    if (hs.startsWith('search?')) return { view: 'search', query: new URLSearchParams(hs.slice(7)).get('q') || '' };
    const p = hs.startsWith('/') ? hs : '/';
    try { return { view: 'files', path: p === '/' ? '/' : '/' + p.slice(1).split('/').map(decodeURIComponent).join('/') }; }
    catch { return { view: 'files', path: '/' }; }
}
const hashFor = (path) => '#/' + (path === '/' ? '' : path.slice(1).split('/').map(encodeURIComponent).join('/'));
function go(path) { if (location.hash !== hashFor(path)) location.hash = hashFor(path); else load(); }

window.addEventListener('hashchange', () => load());

// ------------------------------------------------------------ loading
async function load({ keepSel = false } = {}) {
    const r = routeFromHash();
    const seq = ++S.loadSeq;
    const changedView = r.view !== S.view || r.path !== S.path || r.query !== S.query;
    S.view = r.view; S.query = r.query || '';
    if (r.view === 'files') S.path = r.path;
    if (changedView && !keepSel) { S.sel.clear(); S.anchor = -1; S.focus = -1; }
    $('#search').value = S.view === 'search' ? S.query : '';
    stopPoll();
    renderChrome();
    $('#list').classList.add('loading');
    try {
        let entries;
        if (S.view === 'trash') {
            const res = await api.rpc('files/list_trash', { limit: 1000 });
            entries = res.entries;
        } else if (S.view === 'search') {
            const res = await api.rpc('files/search', { query: S.query, limit: 500 });
            entries = res.entries;
        } else {
            const folder = await api.rpc('files/get_metadata', { path: S.path });
            if (folder.tag !== 'folder') { go(parentPath(S.path)); return; }
            const res = await api.listAll({ path: S.path });
            if (seq !== S.loadSeq) return;
            S.folder = folder;
            entries = res.entries;
            S.cursor = res.cursor;
        }
        if (seq !== S.loadSeq) return;
        setEntries(entries);
        if (S.view === 'files') startPoll();
    } catch (e) {
        if (seq !== S.loadSeq) return;
        if (e.tag === 'unauthorized') return showLogin();
        if (e.tag === 'not_found' && S.view === 'files' && S.path !== '/') { toast(`Folder ${S.path} not found`, 'error'); go(parentPath(S.path)); return; }
        toast(errMsg(e), 'error');
        setEntries([]);
    } finally {
        if (seq === S.loadSeq) $('#list').classList.remove('loading');
    }
}

function setEntries(entries) {
    S.entries = sortEntries(entries);
    S.byId = new Map(S.entries.map(e => [e.id, e]));
    for (const id of [...S.sel]) if (!S.byId.has(id)) S.sel.delete(id);
    if (S.focus >= S.entries.length) S.focus = S.entries.length - 1;
    renderList();
    renderDetails();
}

function sortEntries(list) {
    const { key, dir } = S.sort;
    const coll = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });
    const val = (e) => key === 'size' ? (e.size ?? -1) : key === 'modified' ? (e.deleted_at || e.server_modified || 0) : e.name;
    return [...list].sort((a, b) => {
        if (S.view !== 'trash' && (a.tag === 'folder') !== (b.tag === 'folder')) return a.tag === 'folder' ? -1 : 1;
        const x = val(a), y = val(b);
        const c = key === 'name' ? coll.compare(x, y) : x - y;
        return (c || coll.compare(a.name, b.name)) * dir;
    });
}

// live refresh: one longpoll per tab on the shown folder (§5)
function startPoll() {
    if (!S.cursor) return;
    const ctrl = new AbortController();
    S.poll = ctrl;
    const cursor = S.cursor;
    (async () => {
        let delay = 0;
        while (!ctrl.signal.aborted) {
            try {
                if (delay) await new Promise(r => setTimeout(r, delay));
                const r = await api.request('GET', `changes/longpoll?cursor=${encodeURIComponent(cursor)}&timeout=60`, { signal: ctrl.signal, retry: 0 });
                if (ctrl.signal.aborted) return;
                if (r.changes) { scheduleRefresh(); return; }
                delay = (r.backoff || 0) * 1000;
            } catch (e) {
                if (ctrl.signal.aborted || e.name === 'AbortError') return;
                if (e.tag === 'cursor_reset') { scheduleRefresh(); return; }
                delay = Math.min(60000, (delay || 2000) * 2);
            }
        }
    })();
}
function stopPoll() { if (S.poll) { S.poll.abort(); S.poll = null; } }
let refreshTimer = null;
function scheduleRefresh() {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(() => { load({ keepSel: true }); loadUsage(); }, 300);
}

async function loadUsage() {
    try {
        const u = await api.rpc('users/get_space_usage', {});
        const q = $('#quota');
        q.hidden = false;
        $('.quota-text', q).textContent = u.quota ? `${fmtSize(u.used)} of ${fmtSize(u.quota)} used` : `${fmtSize(u.used)} used`;
        $('.quota-detail', q).textContent = `Files ${fmtSize(u.current)} · Versions ${fmtSize(u.versions)} · Trash ${fmtSize(u.trash)}`;
        const pct = u.quota ? Math.min(100, (u.used / u.quota) * 100) : 0;
        $('.bar span', q).style.width = `${pct}%`;
        $('.bar', q).hidden = !u.quota;
        q.classList.toggle('full', pct > 90);
    } catch { /* ignore */ }
}

// ------------------------------------------------------------ rendering
function renderChrome() {
    $$('.nav-item').forEach(a => a.classList.toggle('active', a.dataset.view === S.view));
    document.body.dataset.view = S.view;
    document.body.dataset.layout = S.layout;
    $('#layoutBtn').replaceChildren(icon(S.layout === 'grid' ? 'list' : 'grid'));
    $('#layoutBtn').title = S.layout === 'grid' ? 'List view' : 'Grid view';
    document.body.classList.toggle('details-open', S.details && S.view !== 'trash');
    // breadcrumbs
    const bc = $('#crumbs');
    bc.replaceChildren();
    if (S.view === 'trash') bc.append(h('span', { class: 'crumb current', text: 'Trash' }));
    else if (S.view === 'search') bc.append(h('span', { class: 'crumb current', text: `Search: “${S.query}”` }));
    else {
        const parts = S.path === '/' ? [] : S.path.slice(1).split('/');
        const mk = (name, path, last) => {
            const c = h(last ? 'span' : 'a', { class: 'crumb' + (last ? ' current' : ''), href: last ? null : hashFor(path), dataset: { path }, text: name });
            c.addEventListener('dragover', (ev) => { if (ev.dataTransfer.types.includes('application/x-drive-ids')) { ev.preventDefault(); c.classList.add('drop'); } });
            c.addEventListener('dragleave', () => c.classList.remove('drop'));
            c.addEventListener('drop', (ev) => { c.classList.remove('drop'); dropInternal(ev, path); });
            return c;
        };
        bc.append(mk('My Drive', '/', parts.length === 0));
        parts.forEach((p, i) => { bc.append(h('span', { class: 'sep', text: '›' })); bc.append(mk(p, '/' + parts.slice(0, i + 1).join('/'), i === parts.length - 1)); });
        // phone: collapse long paths to the last two
        if (parts.length > 2) bc.classList.add('long'); else bc.classList.remove('long');
    }
    $('#emptyTrashBtn').hidden = S.view !== 'trash';
    renderSelBar();
}

function thumbOrIcon(e, size) {
    const box = h('span', { class: 'thumb' });
    if (e.tag === 'folder') box.append(icon('folder', 'ic folder'));
    else if ((e.thumbnails || []).includes(256) && S.view !== 'trash') {
        const img = h('img', { loading: 'lazy', alt: '', src: api.thumbUrl(e, 256), draggable: 'false' });
        img.onerror = () => img.replaceWith(fileIcon(e));
        box.append(img);
        box.classList.add('has-img');
    } else box.append(fileIcon(e));
    if (size) box.classList.add(size);
    return box;
}
function fileIcon(e) {
    const k = e.tag === 'folder' ? 'folder' : kindOf(e);
    const ext = extOf(e.name);
    return h('span', { class: `ficon k-${k}` }, icon('file', 'ic'), ext ? h('span', { class: 'ext', text: ext }) : null);
}

function renderList() {
    const list = $('#list');
    list.replaceChildren();
    list.className = `list ${S.layout}`;
    const showPath = S.view !== 'files';
    if (S.layout === 'list' || isPhone()) {
        const arrow = (k) => S.sort.key === k ? (S.sort.dir > 0 ? ' ▲' : ' ▼') : '';
        list.append(h('div', { class: 'row head', role: 'row' },
            h('span', { class: 'c-check' }, h('input', { type: 'checkbox', 'aria-label': 'Select all', onclick: (ev) => { ev.stopPropagation(); selectAll(ev.target.checked); } })),
            h('span', { class: 'thumb-h' }),
            h('button', { class: 'c-name', 'data-sort': 'name', text: 'Name' + arrow('name') }),
            h('button', { class: 'c-mod', 'data-sort': 'modified', text: (S.view === 'trash' ? 'Deleted' : 'Modified') + arrow('modified') }),
            h('button', { class: 'c-size', 'data-sort': 'size', text: 'Size' + arrow('size') }),
            h('span')));
    }
    S.entries.forEach((e, i) => {
        const sel = S.sel.has(e.id);
        const row = h('div', { class: `row item ${e.tag}${sel ? ' sel' : ''}${i === S.focus ? ' focus' : ''}`, role: 'row',
            dataset: { id: e.id, name: e.name, index: i, tag: e.tag }, draggable: S.view === 'files' && !isPhone() ? 'true' : null, 'aria-selected': sel ? 'true' : 'false' },
        h('span', { class: 'c-check' }, h('input', { type: 'checkbox', tabindex: '-1', 'aria-label': `Select ${e.name}`, checked: sel || null })),
        thumbOrIcon(e),
        h('span', { class: 'c-name' }, h('span', { class: 'name', text: e.name, title: e.name }),
            showPath ? h('span', { class: 'path', text: parentPath(e.original_path || e.path) }) : null,
            h('span', { class: 'meta-phone', text: [e.tag === 'file' ? fmtSize(e.size) : null, fmtTime(e.deleted_at || e.server_modified)].filter(Boolean).join(' · ') })),
        h('span', { class: 'c-mod', text: fmtTime(e.deleted_at || e.server_modified) }),
        h('span', { class: 'c-size', text: e.tag === 'file' ? fmtSize(e.size) : '' }),
        h('button', { class: 'c-more icon', 'aria-label': 'More actions', 'data-more': '1' }, icon('more')));
        list.append(row);
    });
    $('#empty').hidden = S.entries.length > 0;
    $('#empty').textContent = S.view === 'trash' ? 'Trash is empty.' : S.view === 'search' ? 'No matches.' : 'This folder is empty. Drop files here or use Upload.';
    renderSelBar();
}

function updateSelClasses() {
    $$('#list .row.item').forEach(r => {
        const sel = S.sel.has(r.dataset.id);
        r.classList.toggle('sel', sel);
        r.classList.toggle('focus', +r.dataset.index === S.focus);
        r.setAttribute('aria-selected', sel ? 'true' : 'false');
        const cb = $('input', r); if (cb) cb.checked = sel;
    });
    const all = $('#list .row.head input');
    if (all) { all.checked = S.sel.size > 0 && S.sel.size === S.entries.length; all.indeterminate = S.sel.size > 0 && S.sel.size < S.entries.length; }
    renderSelBar();
    renderDetails();
}

const selected = () => S.entries.filter(e => S.sel.has(e.id));

function renderSelBar() {
    const n = S.sel.size;
    document.body.classList.toggle('selecting', n > 0);
    $('#selCount').textContent = n ? `${n} selected` : '';
    const one = n === 1 ? selected()[0] : null;
    const trash = S.view === 'trash';
    const set = (act, show) => $$(`[data-action="${act}"]`).forEach(b => { b.hidden = !show; });
    set('download', n > 0 && !trash);
    set('rename', !!one && !trash);
    set('move', n > 0 && !trash);
    set('copy', n > 0 && !trash);
    set('delete', n > 0 && !trash);
    set('versions', !!one && one.tag === 'file' && !trash);
    set('restore', n > 0 && trash);
    set('purge', n > 0 && trash);
    set('clear', n > 0);
    set('upload', n === 0 && S.view === 'files');
    set('newfolder', n === 0 && S.view === 'files');
}

// details pane (desktop): preview + info + versions of the focused/selected item
let detailsCleanup = () => {};
let detailsFor = null;
function renderDetails(force = false) {
    const pane = $('#details');
    if (!S.details || isPhone() || S.view === 'trash') { detailsCleanup(); detailsCleanup = () => {}; detailsFor = null; return; }
    const sel = selected();
    const e = sel.length === 1 ? sel[0] : null;
    const key = e ? `${e.id}@${e.rev || ''}@${(e.thumbnails || []).join()}` : `n${sel.length}@${S.path}`;
    if (key === detailsFor && !force) return;
    detailsFor = key;
    detailsCleanup(); detailsCleanup = () => {};
    pane.replaceChildren();
    const head = h('div', { class: 'details-head' }, h('span', { class: 'details-title', text: e ? e.name : sel.length ? `${sel.length} items` : (S.folder && S.view === 'files' ? (S.folder.name || 'My Drive') : '') }),
        h('button', { class: 'icon', title: 'Close details', onclick: () => toggleDetails(false) }, icon('close')));
    pane.append(head);
    if (!e) {
        if (!sel.length) pane.append(h('p', { class: 'muted', text: 'Select a file to see its preview, details and versions.' }));
        else pane.append(h('p', { class: 'muted', text: `${fmtSize(sel.reduce((a, x) => a + (x.size || 0), 0))} in selected files` }));
        return;
    }
    const pv = h('div', { class: 'details-preview' });
    pane.append(pv);
    if (e.tag === 'file') {
        detailsCleanup = renderPreview(pv, e, { small: true });
        pv.addEventListener('dblclick', () => openViewer(e));
    } else pv.append(thumbOrIcon(e, 'big'));
    const dl = h('dl', { class: 'info' });
    const add = (k, v) => { if (v) dl.append(h('dt', { text: k }), h('dd', { text: v })); };
    add('Type', e.tag === 'folder' ? 'Folder' : e.mime);
    add('Size', e.tag === 'file' ? `${fmtSize(e.size)} (${e.size.toLocaleString()} bytes)` : null);
    add('Location', parentPath(e.path));
    add('Modified', e.mtime ? new Date(e.mtime).toLocaleString() : null);
    add('Uploaded', new Date(e.server_modified).toLocaleString());
    pane.append(dl);
    if (e.tag === 'file') {
        pane.append(h('div', { class: 'details-actions' },
            h('button', { class: 'btn', onclick: () => openViewer(e) }, 'Open'),
            h('a', { class: 'btn', href: api.contentUrl(e.id, { dl: 1 }), download: e.name }, 'Download')));
        const vbox = h('div', { class: 'versions' }, h('h3', { text: 'Versions' }), h('div', { class: 'muted', text: 'Loading…' }));
        pane.append(vbox);
        loadVersions(e, vbox);
    }
}
function toggleDetails(on = !S.details) {
    S.details = on;
    localStorage.setItem('drive.details', on ? '1' : '0');
    renderChrome();
    detailsFor = null;
    renderDetails();
}

async function loadVersions(e, box) {
    try {
        const r = await api.rpc('files/list_revisions', { id: e.id, limit: 100 });
        const list = h('ol', { class: 'version-list' });
        r.entries.forEach((v, i) => {
            list.append(h('li', { dataset: { rev: v.rev } },
                h('div', { class: 'v-main' }, h('span', { class: 'v-time', text: new Date(v.server_modified).toLocaleString() }),
                    h('span', { class: 'v-meta', text: `${fmtSize(v.size)}${v.author ? ' · ' + v.author : ''}${i === 0 && !r.is_deleted ? ' · current' : ''}` })),
                h('div', { class: 'v-actions' },
                    h('a', { class: 'btn small', href: api.contentUrl(e.id, { rev: v.rev, dl: 1 }), download: e.name, title: 'Download this version' }, icon('download')),
                    i === 0 && !r.is_deleted ? null : h('button', { class: 'btn small', 'data-restore-rev': v.rev, title: 'Make this the current version',
                        onclick: async () => {
                            await guard(api.rpc('files/restore_revision', { id: e.id, rev: v.rev }), 'Version restored');
                            await load({ keepSel: true }); detailsFor = null; renderDetails();
                        } }, 'Restore'))));
        });
        box.replaceChildren(h('h3', { text: `Versions (${r.entries.length})` }), list);
    } catch (err) { box.replaceChildren(h('h3', { text: 'Versions' }), h('div', { class: 'muted', text: errMsg(err) })); }
}

// ------------------------------------------------------------ selection + input
function setFocus(i, { extend = false, toggle = false, only = true } = {}) {
    if (!S.entries.length) return;
    i = Math.max(0, Math.min(S.entries.length - 1, i));
    if (extend && S.anchor >= 0) {
        S.sel.clear();
        const [a, b] = [Math.min(S.anchor, i), Math.max(S.anchor, i)];
        for (let k = a; k <= b; k++) S.sel.add(S.entries[k].id);
    } else if (toggle) {
        const id = S.entries[i].id;
        if (S.sel.has(id)) S.sel.delete(id); else S.sel.add(id);
        S.anchor = i;
    } else if (only) {
        S.sel.clear(); S.sel.add(S.entries[i].id); S.anchor = i;
    }
    S.focus = i;
    updateSelClasses();
    $(`#list .row.item[data-index="${i}"]`)?.scrollIntoView({ block: 'nearest' });
}
function selectAll(on = true) {
    S.sel = new Set(on ? S.entries.map(e => e.id) : []);
    updateSelClasses();
}
function clearSel() { S.sel.clear(); S.anchor = -1; updateSelClasses(); }

function openEntry(e) {
    if (S.view === 'trash') return;
    if (e.tag === 'folder') go(e.path);
    else openViewer(e);
}

function rowOf(ev) { return ev.target.closest('.row.item'); }
let longPress = null, touchMoved = false, suppressClick = false;

function bindList() {
    const list = $('#list');
    list.addEventListener('click', (ev) => {
        if (suppressClick) { suppressClick = false; return; }
        const sortBtn = ev.target.closest('[data-sort]');
        if (sortBtn) {
            const k = sortBtn.dataset.sort;
            S.sort = { key: k, dir: S.sort.key === k ? -S.sort.dir : 1 };
            localStorage.setItem('drive.sort', JSON.stringify(S.sort));
            setEntries(S.entries);
            return;
        }
        const row = rowOf(ev);
        if (!row) { if (ev.target === list) clearSel(); return; }
        const i = +row.dataset.index;
        if (ev.target.closest('[data-more]')) { ev.stopPropagation(); if (!S.sel.has(row.dataset.id)) setFocus(i); contextMenu(ev.clientX, ev.clientY); return; }
        if (ev.target.closest('.c-check')) { setFocus(i, { toggle: true }); return; }
        if (isPhone() || ('ontouchstart' in window && ev.pointerType === 'touch')) {
            if (S.sel.size) setFocus(i, { toggle: true });
            else openEntry(S.entries[i]);
            return;
        }
        setFocus(i, { extend: ev.shiftKey, toggle: ev.ctrlKey || ev.metaKey });
    });
    list.addEventListener('dblclick', (ev) => {
        const row = rowOf(ev);
        if (row && !isPhone() && !ev.target.closest('.c-check,[data-more]')) openEntry(S.entries[+row.dataset.index]);
    });
    list.addEventListener('contextmenu', (ev) => {
        const row = rowOf(ev);
        if (!row || isPhone()) return;
        ev.preventDefault();
        if (!S.sel.has(row.dataset.id)) setFocus(+row.dataset.index);
        contextMenu(ev.clientX, ev.clientY);
    });
    // long-press to select (touch)
    list.addEventListener('touchstart', (ev) => {
        const row = rowOf(ev);
        if (!row || ev.touches.length > 1) return;
        touchMoved = false;
        clearTimeout(longPress);
        longPress = setTimeout(() => {
            if (touchMoved) return;
            navigator.vibrate?.(30);
            setFocus(+row.dataset.index, { toggle: true });
            suppressClick = true;
        }, 500);
    }, { passive: true });
    list.addEventListener('touchmove', () => { touchMoved = true; clearTimeout(longPress); }, { passive: true });
    list.addEventListener('touchend', () => clearTimeout(longPress));
    list.addEventListener('touchcancel', () => clearTimeout(longPress));
    // internal drag (move)
    list.addEventListener('dragstart', (ev) => {
        const row = rowOf(ev);
        if (!row) return;
        if (!S.sel.has(row.dataset.id)) setFocus(+row.dataset.index);
        ev.dataTransfer.setData('application/x-drive-ids', JSON.stringify([...S.sel]));
        ev.dataTransfer.effectAllowed = 'copyMove';
    });
}

document.addEventListener('keydown', (ev) => {
    if ($('#app').hidden) return;
    if (!$('#viewer').hidden) return viewerKey(ev);
    if ($('#dlg').open || $('.menu-pop')) return;
    const t = ev.target;
    if (t.matches('input, textarea, select') && t.type !== 'checkbox') {
        if (ev.key === 'Escape') t.blur();
        return;
    }
    const mod = ev.ctrlKey || ev.metaKey;
    const cols = S.layout === 'grid' && !isPhone() ? Math.max(1, Math.round($('#list').clientWidth / ($('#list .row.item')?.offsetWidth || 160))) : 1;
    const k = ev.key;
    const nav = (d) => { ev.preventDefault(); setFocus(S.focus < 0 ? 0 : S.focus + d, { extend: ev.shiftKey, only: !mod, toggle: false }); };
    if (k === 'ArrowDown') nav(cols);
    else if (k === 'ArrowUp') nav(-cols);
    else if (k === 'ArrowRight' && cols > 1) nav(1);
    else if (k === 'ArrowLeft' && cols > 1) nav(-1);
    else if (k === 'Home') nav(-S.entries.length);
    else if (k === 'End') nav(S.entries.length);
    else if (k === 'Enter' && S.focus >= 0) { ev.preventDefault(); openEntry(S.entries[S.focus]); }
    else if (k === ' ' && S.focus >= 0) { ev.preventDefault(); const e = S.entries[S.focus]; if (e.tag === 'file') openViewer(e); else setFocus(S.focus, { toggle: true }); }
    else if ((k === 'Backspace' || (k === 'ArrowUp' && ev.altKey)) && S.view === 'files' && S.path !== '/') { ev.preventDefault(); go(parentPath(S.path)); }
    else if (k === 'Delete' && S.sel.size) { ev.preventDefault(); actions[S.view === 'trash' ? 'purge' : 'delete'](); }
    else if (k === 'F2' && S.sel.size === 1) { ev.preventDefault(); actions.rename(); }
    else if (mod && k === 'a') { ev.preventDefault(); selectAll(); }
    else if (mod && (k === 'c' || k === 'x') && S.sel.size && S.view !== 'trash') { S.clipboard = { op: k === 'c' ? 'copy' : 'move', ids: [...S.sel] }; toast(`${S.sel.size} item(s) ${k === 'c' ? 'copied' : 'cut'}; paste with Ctrl+V`); }
    else if (mod && k === 'v' && S.clipboard && S.view === 'files') { ev.preventDefault(); paste(); }
    else if (k === 'Escape') clearSel();
    else if (k === '/' ) { ev.preventDefault(); $('#search').focus(); }
    else if (k === 'i' && !mod) toggleDetails();
    else if (k === 'N' && ev.shiftKey && S.view === 'files') actions.newfolder();
    else if (k === 'u' && !mod && S.view === 'files') $('#filePick').click();
});

// ------------------------------------------------------------ menus + dialogs
function closeMenus() { $$('.menu-pop').forEach(m => m.remove()); }
document.addEventListener('click', (ev) => { if (!ev.target.closest('.menu-pop')) closeMenus(); }, true);

function popup(x, y, items) {
    closeMenus();
    const m = h('div', { class: 'menu-pop', role: 'menu' });
    for (const it of items) {
        if (!it) continue;
        m.append(h('button', { role: 'menuitem', 'data-menu': it.id, onclick: () => { closeMenus(); it.run(); } }, it.icon ? icon(it.icon) : null, it.label));
    }
    document.body.append(m);
    const r = m.getBoundingClientRect();
    m.style.left = `${Math.max(4, Math.min(x, innerWidth - r.width - 4))}px`;
    m.style.top = `${Math.max(4, Math.min(y, innerHeight - r.height - 4))}px`;
    m.querySelector('button')?.focus();
    m.addEventListener('keydown', (ev) => {
        const bs = $$('button', m); const i = bs.indexOf(document.activeElement);
        if (ev.key === 'ArrowDown') { ev.preventDefault(); bs[(i + 1) % bs.length].focus(); }
        if (ev.key === 'ArrowUp') { ev.preventDefault(); bs[(i - 1 + bs.length) % bs.length].focus(); }
        if (ev.key === 'Escape') closeMenus();
    });
}
function contextMenu(x, y) {
    const sel = selected(), one = sel.length === 1 ? sel[0] : null;
    if (S.view === 'trash') return popup(x, y, [{ id: 'restore', label: 'Restore', icon: 'restore', run: actions.restore }, { id: 'purge', label: 'Delete forever', icon: 'trash', run: actions.purge }]);
    popup(x, y, [
        one && { id: 'open', label: 'Open', icon: one.tag === 'folder' ? 'folder' : 'file', run: () => openEntry(one) },
        { id: 'download', label: 'Download', icon: 'download', run: actions.download },
        one && { id: 'rename', label: 'Rename', icon: 'rename', run: actions.rename },
        { id: 'move', label: 'Move to…', icon: 'move', run: actions.move },
        { id: 'copy', label: 'Copy to…', icon: 'copy', run: actions.copy },
        one && one.tag === 'file' && { id: 'versions', label: 'Versions', icon: 'history', run: actions.versions },
        { id: 'delete', label: 'Move to trash', icon: 'trash', run: actions.delete },
    ]);
}

function dialog(title, body, buttons) {
    const d = $('#dlg');
    return new Promise((resolve) => {
        d.replaceChildren();
        const form = h('form', { method: 'dialog', class: 'dlg-form' }, h('h2', { text: title }), body,
            h('div', { class: 'dlg-buttons' }, ...buttons.map(b => h('button', { value: b.value, class: b.primary ? 'btn primary' : 'btn', 'data-dlg': b.value, type: b.primary ? 'submit' : 'button',
                onclick: b.primary ? null : () => { d.close(b.value); } }, b.label))));
        form.addEventListener('submit', (ev) => { ev.preventDefault(); d.close(buttons.find(b => b.primary)?.value); });
        d.append(form);
        d.onclose = () => resolve(d.returnValue);
        d.returnValue = '';
        d.showModal();
        const inp = $('input', d);
        if (inp) { inp.focus(); const dot = inp.value.lastIndexOf('.'); inp.setSelectionRange(0, dot > 0 && inp.dataset.file ? dot : inp.value.length); }
    });
}
async function prompt(title, value = '', label = 'Name', isFile = false) {
    const inp = h('input', { type: 'text', value, 'aria-label': label, id: 'dlgInput', autocomplete: 'off', dataset: isFile ? { file: '1' } : {} });
    const r = await dialog(title, h('label', { class: 'field' }, h('span', { text: label }), inp), [{ value: 'cancel', label: 'Cancel' }, { value: 'ok', label: 'OK', primary: true }]);
    return r === 'ok' ? inp.value.trim() : null;
}
const confirmDlg = async (title, text, ok = 'OK') =>
    (await dialog(title, h('p', { text }), [{ value: 'cancel', label: 'Cancel' }, { value: 'ok', label: ok, primary: true }])) === 'ok';

// folder picker for move/copy
async function pickFolder(title, verb, exclude) {
    const d = $('#dlg');
    let path = S.view === 'files' ? S.path : '/';
    return new Promise((resolve) => {
        const listBox = h('div', { class: 'picker-list' });
        const crumb = h('div', { class: 'picker-path' });
        let done = false;
        const render = async () => {
            crumb.textContent = path === '/' ? 'My Drive' : 'My Drive' + path.replace(/\//g, ' › ');
            listBox.replaceChildren(h('div', { class: 'muted', text: 'Loading…' }));
            try {
                const r = await api.listAll({ path });
                listBox.replaceChildren();
                if (path !== '/') listBox.append(h('button', { type: 'button', class: 'picker-item up', onclick: () => { path = parentPath(path); render(); } }, icon('left'), '..'));
                for (const e of r.entries) if (e.tag === 'folder' && !exclude.has(e.id))
                    listBox.append(h('button', { type: 'button', class: 'picker-item', dataset: { name: e.name }, onclick: () => { path = e.path; render(); } }, icon('folder', 'ic folder'), e.name));
            } catch (e) { listBox.replaceChildren(h('div', { class: 'muted', text: errMsg(e) })); }
        };
        d.replaceChildren(h('form', { method: 'dialog', class: 'dlg-form picker' }, h('h2', { text: title }), crumb, listBox,
            h('div', { class: 'dlg-buttons' },
                h('button', { type: 'button', class: 'btn', onclick: async () => {
                    const name = await (async () => { const inp = h('input', { type: 'text', placeholder: 'New folder', 'aria-label': 'Folder name' }); listBox.prepend(h('div', { class: 'picker-new' }, inp, h('button', { type: 'button', class: 'btn small', text: 'Create', onclick: async () => {
                        const n = inp.value.trim(); if (!n) return;
                        try { await api.rpc('files/create_folder', { path: joinPath(path, n) }); path = joinPath(path, n); render(); } catch (e) { toast(errMsg(e), 'error'); }
                    } }))); inp.focus(); })();
                    return name;
                } }, 'New folder'),
                h('button', { type: 'button', class: 'btn', 'data-dlg': 'cancel', onclick: () => { done = true; d.close(); resolve(null); } }, 'Cancel'),
                h('button', { type: 'button', class: 'btn primary', 'data-dlg': 'ok', onclick: () => { done = true; d.close(); resolve(path); } }, verb))));
        d.onclose = () => { if (!done) resolve(null); };
        d.showModal();
        render();
    });
}

// ------------------------------------------------------------ actions
function resultSummary(res, verb) {
    const errs = res.entries.filter(r => r.tag === 'error');
    if (errs.length) toast(`${res.entries.length - errs.length} ${verb}, ${errs.length} failed: ${errMsg(errs[0].error)}`, 'error');
    else toast(`${res.entries.length} item(s) ${verb}`);
}
const actions = {
    async newfolder() {
        const name = await prompt('New folder', 'Untitled folder');
        if (!name) return;
        const e = await guard(api.rpc('files/create_folder', { path: joinPath(S.path, name), autorename: true }));
        await load();
        const i = S.entries.findIndex(x => x.id === e.id);
        if (i >= 0) setFocus(i);
    },
    async rename() {
        const e = selected()[0];
        if (!e) return;
        const name = await prompt('Rename', e.name, 'New name', e.tag === 'file');
        if (!name || name === e.name) return;
        await guard(api.rpc('files/move', { from_id: e.id, to_path: joinPath(parentPath(e.path), name) }), 'Renamed');
        await load({ keepSel: true });
    },
    async delete() {
        const sel = selected();
        if (!sel.length) return;
        const res = await guard(api.rpc('files/delete_batch', { entries: sel.map(e => ({ id: e.id })) }));
        resultSummary(res, 'moved to trash');
        clearSel(); await load(); loadUsage();
    },
    async restore() {
        const sel = selected();
        const res = { entries: [] };
        for (const e of sel) {
            try { res.entries.push({ tag: 'ok', entry: await api.rpc('files/restore', { id: e.id }) }); }
            catch (err) { res.entries.push({ tag: 'error', error: err }); }
        }
        resultSummary(res, 'restored');
        clearSel(); await load(); loadUsage();
    },
    async purge() {
        const sel = selected();
        if (!sel.length || !await confirmDlg('Delete forever?', `${sel.length} item(s) will be deleted permanently, with all their versions.`, 'Delete forever')) return;
        for (const e of sel) await guard(api.rpc('files/purge', { id: e.id })).catch(() => {});
        clearSel(); await load(); loadUsage();
    },
    async emptyTrash() {
        if (!await confirmDlg('Empty trash?', 'Everything in the trash will be deleted permanently.', 'Empty trash')) return;
        const r = await guard(api.rpc('files/empty_trash', {}));
        toast(`${r.purged} item(s) deleted`);
        await load(); loadUsage();
    },
    async move() { await moveCopy('move'); },
    async copy() { await moveCopy('copy'); },
    download() {
        const sel = selected();
        if (!sel.length) return;
        const a = h('a', { href: sel.length === 1 && sel[0].tag === 'file' ? api.contentUrl(sel[0].id, { dl: 1 }) : api.zipUrl(sel.map(e => e.id), sel.length > 1 ? 'download.zip' : null), download: '' });
        document.body.append(a); a.click(); a.remove();
    },
    versions() {
        const e = selected()[0];
        if (isPhone()) { openViewer(e, { versions: true }); return; }
        toggleDetails(true);
        setTimeout(() => $('#details .versions')?.scrollIntoView({ behavior: 'smooth' }), 50);
    },
    upload() { $('#filePick').click(); },
    uploadFolder() { $('#dirPick').click(); },
    clear: () => clearSel(),
};
async function moveCopy(op) {
    const sel = selected();
    if (!sel.length) return;
    const dest = await pickFolder(op === 'move' ? `Move ${sel.length} item(s) to…` : `Copy ${sel.length} item(s) to…`, op === 'move' ? 'Move here' : 'Copy here', new Set(sel.map(e => e.id)));
    if (dest == null) return;
    await doMoveCopy(op, sel.map(e => e.id), dest);
}
async function doMoveCopy(op, ids, dest) {
    const items = ids.map(id => S.byId.get(id)).filter(Boolean);
    if (!items.length) return;
    if (op === 'move' && items.every(e => parentPath(e.path) === dest)) return;
    const res = await guard(api.rpc(`files/${op}_batch`, { entries: items.map(e => ({ from_id: e.id, to_path: joinPath(dest, e.name), autorename: op === 'copy' || undefined })) }));
    resultSummary(res, op === 'move' ? 'moved' : 'copied');
    clearSel(); await load();
}
async function paste() {
    const c = S.clipboard;
    const items = [];
    for (const id of c.ids) {
        const e = S.byId.get(id) || await api.rpc('files/get_metadata', { id }).catch(() => null);
        if (e) items.push(e);
    }
    const res = await guard(api.rpc(`files/${c.op}_batch`, { entries: items.map(e => ({ from_id: e.id, to_path: joinPath(S.path, e.name), autorename: true })) }));
    resultSummary(res, c.op === 'move' ? 'moved' : 'copied');
    if (c.op === 'move') S.clipboard = null;
    await load();
}
function dropInternal(ev, destPath) {
    const raw = ev.dataTransfer.getData('application/x-drive-ids');
    if (!raw) return false;
    ev.preventDefault(); ev.stopPropagation();
    const ids = JSON.parse(raw).filter(id => { const e = S.byId.get(id); return e && e.path !== destPath; });
    doMoveCopy(ev.ctrlKey || ev.altKey ? 'copy' : 'move', ids, destPath);
    return true;
}

// ------------------------------------------------------------ upload UI
// Files whose name already exists in the shown folder: ask "replace" (a new
// version, the old one stays in the version history) or "keep both".
async function enqueue(files, base = S.path) {
    if (!files.length) return;
    const existing = base === S.path && S.view === 'files'
        ? new Set(S.entries.filter(e => e.tag === 'file').map(e => e.name)) : new Set();
    const clash = files.filter(({ file, rel }) => existing.has(rel || file.name));
    let replace = false;
    if (clash.length) {
        const r = await dialog(clash.length === 1 ? `“${clash[0].file.name}” already exists` : `${clash.length} files already exist`,
            h('p', { text: 'Replace them with a new version (the current one is kept in the version history), or keep both?' }),
            [{ value: 'cancel', label: 'Cancel' }, { value: 'both', label: 'Keep both' }, { value: 'replace', label: 'Replace', primary: true }]);
        if (r !== 'replace' && r !== 'both') return;
        replace = r === 'replace';
    }
    const dest = ({ file, rel }) => ({ file, dest: joinPath(base, rel || file.name) });
    if (replace) {
        await up.add(clash.map(dest), { mode: 'overwrite' });
        files = files.filter(f => !clash.includes(f));
    }
    if (files.length) await up.add(files.map(dest));
    $('#uploads').classList.remove('collapsed');
}
async function entriesFromDrop(dt) {
    const out = [], dirs = [];
    const items = [...(dt.items || [])].filter(i => i.kind === 'file');
    const roots = items.map(i => i.webkitGetAsEntry ? i.webkitGetAsEntry() : null);
    if (!roots.some(Boolean)) return { files: [...dt.files].map(f => ({ file: f, rel: f.name })), dirs };
    const readAll = (dir) => new Promise((ok, fail) => {
        const r = dir.createReader(), acc = [];
        const step = () => r.readEntries(b => { if (!b.length) ok(acc); else { acc.push(...b); step(); } }, fail);
        step();
    });
    const walk = async (ent, prefix) => {
        if (ent.isFile) out.push({ file: await new Promise((ok, fail) => ent.file(ok, fail)), rel: prefix + ent.name });
        else if (ent.isDirectory) {
            const kids = await readAll(ent);
            if (!kids.length) dirs.push(prefix + ent.name);
            for (const k of kids) await walk(k, prefix + ent.name + '/');
        }
    };
    for (let i = 0; i < roots.length; i++) {
        if (roots[i]) await walk(roots[i], '');
        else { const f = items[i].getAsFile(); if (f) out.push({ file: f, rel: f.name }); }
    }
    return { files: out, dirs };
}
function bindDrop() {
    const main = $('#main');
    let depth = 0;
    const isFiles = (ev) => ev.dataTransfer && [...ev.dataTransfer.types].includes('Files');
    main.addEventListener('dragenter', (ev) => { if (isFiles(ev) && S.view === 'files') { depth++; main.classList.add('dropping'); } });
    main.addEventListener('dragleave', () => { if (--depth <= 0) { depth = 0; main.classList.remove('dropping'); } });
    main.addEventListener('dragover', (ev) => {
        if (S.view !== 'files') return;
        const internal = ev.dataTransfer.types.includes('application/x-drive-ids');
        if (!isFiles(ev) && !internal) return;
        ev.preventDefault();
        $$('.row.drop').forEach(r => r.classList.remove('drop'));
        const row = rowOf(ev);
        if (row && row.dataset.tag === 'folder' && !(internal && S.sel.has(row.dataset.id))) row.classList.add('drop');
        ev.dataTransfer.dropEffect = internal ? (ev.ctrlKey || ev.altKey ? 'copy' : 'move') : 'copy';
    });
    main.addEventListener('drop', async (ev) => {
        depth = 0; main.classList.remove('dropping');
        $$('.row.drop').forEach(r => r.classList.remove('drop'));
        if (S.view !== 'files') return;
        const row = rowOf(ev);
        const target = row && row.dataset.tag === 'folder' ? S.byId.get(row.dataset.id).path : S.path;
        if (ev.dataTransfer.types.includes('application/x-drive-ids')) { if (target !== S.path) dropInternal(ev, target); else ev.preventDefault(); return; }
        if (!isFiles(ev)) return;
        ev.preventDefault();
        const { files, dirs } = await entriesFromDrop(ev.dataTransfer);
        for (const d of dirs) await api.rpc('files/create_folder', { path: joinPath(target, d), parents: true }).catch(() => {});
        enqueue(files, target);
        if (dirs.length && !files.length) load();
    });
}

function renderUploads(items) {
    const panel = $('#uploads');
    const st = up.stats();
    panel.hidden = items.length === 0;
    if (!items.length) return;
    const pct = st.total ? Math.floor((st.done / st.total) * 100) : 100;
    $('#upTitle').textContent = st.active ? `Uploading ${st.active} item(s) · ${pct}%` : `${items.length} upload(s) complete`;
    $('#upBar').style.width = `${pct}%`;
    $('#upPauseAll').replaceChildren(icon(up.globalPaused ? 'play' : 'pause'));
    $('#upPauseAll').title = up.globalPaused ? 'Resume all' : 'Pause all';
    const list = $('#upList');
    const existing = new Map($$('.up-item', list).map(x => [x.dataset.key, x]));
    for (const it of items) {
        let row = existing.get(it.key);
        existing.delete(it.key);
        if (!row) {
            row = h('div', { class: 'up-item', dataset: { key: it.key } },
                h('div', { class: 'up-line' }, h('span', { class: 'up-name', text: it.name, title: it.dest }),
                    h('span', { class: 'up-btns' },
                        h('button', { class: 'icon small', 'data-up': 'toggle', onclick: () => (it.paused || it.state === 'error') ? up.resume(it) : up.pause(it) }),
                        h('button', { class: 'icon small', 'data-up': 'pick', title: 'Pick the file again', onclick: () => repick(it) }, icon('upload')),
                        h('button', { class: 'icon small', 'data-up': 'cancel', title: 'Cancel', onclick: () => up.cancel(it) }, icon('close')))),
                h('div', { class: 'up-prog' }, h('span')),
                h('div', { class: 'up-status' }));
            list.append(row);
        }
        const p = it.size ? up.progressBytes(it) / it.size : 1;
        $('.up-prog span', row).style.width = `${Math.floor(p * 100)}%`;
        row.dataset.state = it.paused && it.state !== 'done' ? 'paused' : it.state;
        const status = it.paused && it.state !== 'done' ? 'Paused'
            : it.state === 'queued' ? 'Waiting'
            : it.state === 'hashing' ? `Preparing ${Math.floor((it.hashedBytes / Math.max(1, it.size)) * 100)}%`
            : it.state === 'hashed' ? 'Waiting to send'
            : it.state === 'uploading' ? (it.needBytes != null ? `Sending ${fmtSize(it.sentBytes)} of ${fmtSize(it.needBytes)}${it.needBytes < it.size ? ` (${fmtSize(it.size - it.needBytes)} already on the server)` : ''}` : 'Starting')
            : it.state === 'finishing' ? 'Finishing'
            : it.state === 'done' ? (it.needBytes != null && it.needBytes < it.size ? `Done · ${fmtSize(it.size - it.needBytes)} deduplicated` : `Done · ${fmtSize(it.size)}`)
            : it.state === 'needfile' ? 'Pick the file again to continue'
            : `Error: ${errMsg(it.error || {})}`;
        $('.up-status', row).textContent = status;
        const tg = $('[data-up="toggle"]', row);
        tg.hidden = it.state === 'done' || it.state === 'needfile';
        const resumeable = it.paused || it.state === 'error';
        tg.replaceChildren(icon(resumeable ? 'play' : 'pause'));
        tg.title = resumeable ? 'Resume' : 'Pause';
        $('[data-up="pick"]', row).hidden = it.state !== 'needfile';
        $('[data-up="cancel"]', row).hidden = it.state === 'done';
    }
    for (const row of existing.values()) row.remove();
}
function repick(it) {
    const inp = h('input', { type: 'file' });
    inp.onchange = () => { if (inp.files[0] && !up.attach(it, inp.files[0])) toast('That is not the same file (name or size differ).', 'error'); };
    inp.click();
}

// ------------------------------------------------------------ viewer (full screen, swipe)
let viewerIdx = -1, viewerCleanup = () => {};
function viewerFiles() { return S.entries.filter(e => e.tag === 'file'); }
function openViewer(e, opts = {}) {
    const files = viewerFiles();
    viewerIdx = files.findIndex(x => x.id === e.id);
    if (viewerIdx < 0) return;
    $('#viewer').hidden = false;
    document.body.classList.add('viewing');
    showViewer(opts);
}
function showViewer(opts = {}) {
    const files = viewerFiles();
    const e = files[viewerIdx];
    if (!e) return closeViewer();
    viewerCleanup();
    const v = $('#viewer');
    $('#vName').textContent = e.name;
    $('#vMeta').textContent = `${fmtSize(e.size)} · ${fmtTime(e.server_modified)}`;
    $('#vDownload').href = api.contentUrl(e.id, { dl: 1 });
    $('#vDownload').setAttribute('download', e.name);
    $('#vPrev').disabled = viewerIdx === 0;
    $('#vNext').disabled = viewerIdx === files.length - 1;
    v.dataset.id = e.id;
    const body = $('#vBody');
    viewerCleanup = renderPreview(body, e, { full: true });
    $('#vVersions').hidden = !opts.versions;
    if (opts.versions) loadVersions(e, $('#vVersions'));
}
function closeViewer() {
    viewerCleanup(); viewerCleanup = () => {};
    $('#viewer').hidden = true;
    document.body.classList.remove('viewing');
    $('#vBody').replaceChildren();
}
function viewerStep(d) {
    const n = viewerFiles().length;
    const i = viewerIdx + d;
    if (i < 0 || i >= n) return;
    viewerIdx = i;
    showViewer();
}
function viewerKey(ev) {
    if (ev.target.matches('input, textarea')) return;
    if (ev.key === 'Escape') { ev.preventDefault(); closeViewer(); }
    else if (ev.key === 'ArrowLeft') { ev.preventDefault(); viewerStep(-1); }
    else if (ev.key === 'ArrowRight') { ev.preventDefault(); viewerStep(1); }
}
function bindViewer() {
    $('#vClose').onclick = closeViewer;
    $('#vPrev').onclick = () => viewerStep(-1);
    $('#vNext').onclick = () => viewerStep(1);
    const body = $('#vBody');
    let x0 = 0, y0 = 0, t0 = 0, tracking = false;
    body.addEventListener('touchstart', (ev) => {
        if (ev.touches.length !== 1) { tracking = false; return; }
        tracking = true; x0 = ev.touches[0].clientX; y0 = ev.touches[0].clientY; t0 = Date.now();
    }, { passive: true });
    body.addEventListener('touchmove', (ev) => {
        if (!tracking || ev.touches.length !== 1) return;
        const dx = ev.touches[0].clientX - x0, dy = ev.touches[0].clientY - y0;
        // follow the finger for horizontal swipes, unless the content scrolls (pdf/text) or is zoomed
        if (Math.abs(dx) > Math.abs(dy) && (visualViewport?.scale || 1) <= 1.01) body.style.transform = `translateX(${dx}px)`;
        else if (dy > 0 && body.scrollTop <= 0 && body.dataset.kind !== 'pdf' && body.dataset.kind !== 'text') body.style.transform = `translateY(${dy}px)`;
    }, { passive: true });
    body.addEventListener('touchend', (ev) => {
        body.style.transform = '';
        if (!tracking) return;
        tracking = false;
        const t = ev.changedTouches[0];
        const dx = t.clientX - x0, dy = t.clientY - y0, fast = Date.now() - t0 < 600;
        if ((visualViewport?.scale || 1) > 1.01) return;
        if (Math.abs(dx) > 60 && Math.abs(dx) > Math.abs(dy) * 1.5 && (fast || Math.abs(dx) > innerWidth / 3)) viewerStep(dx < 0 ? 1 : -1);
        else if (dy > 100 && Math.abs(dy) > Math.abs(dx) * 1.5 && body.scrollTop <= 0 && body.dataset.kind !== 'pdf' && body.dataset.kind !== 'text') closeViewer();
    });
}

// ------------------------------------------------------------ share target
async function takeShared() {
    const params = new URLSearchParams(location.search);
    if (!params.has('share')) return;
    history.replaceState(null, '', location.pathname + location.hash);
    let recs = [];
    try { recs = await idb.all('share'); } catch { return; }
    if (!recs.length) return;
    const files = recs.flatMap(r => r.files || []);
    const texts = recs.map(r => [r.title, r.text, r.url].filter(Boolean).join('\n')).filter(Boolean);
    const base = S.path;
    const ok = await dialog('Save shared items', h('p', { text: `${files.length} file(s)${texts.length ? ` and ${texts.length} text/link(s)` : ''} → ${base === '/' ? 'My Drive' : base}` }),
        [{ value: 'cancel', label: 'Discard' }, { value: 'ok', label: 'Upload', primary: true }]);
    for (const r of recs) await idb.del('share', r.key).catch(() => {});
    if (ok !== 'ok') return;
    const list = files.map(f => ({ file: f, rel: f.name }));
    texts.forEach((t, i) => list.push({ file: new File([t], `Shared ${new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-')}${i ? '-' + i : ''}.txt`, { type: 'text/plain' }) }));
    enqueue(list, base);
}

// ------------------------------------------------------------ boot
function bindChrome() {
    $('#layoutBtn').onclick = () => { S.layout = S.layout === 'grid' ? 'list' : 'grid'; localStorage.setItem('drive.layout', S.layout); renderChrome(); renderList(); };
    $('#searchForm').onsubmit = (ev) => {
        ev.preventDefault();
        const q = $('#search').value.trim();
        location.hash = q ? 'search?' + new URLSearchParams({ q }) : hashFor(S.path);
    };
    $('#filePick').onchange = (ev) => { enqueue([...ev.target.files].map(f => ({ file: f, rel: f.name }))); ev.target.value = ''; };
    $('#dirPick').onchange = (ev) => { enqueue([...ev.target.files].map(f => ({ file: f, rel: f.webkitRelativePath || f.name }))); ev.target.value = ''; };
    $$('[data-action]').forEach(b => b.addEventListener('click', (ev) => { ev.preventDefault(); actions[b.dataset.action]?.(); }));
    $('#newBtn').onclick = (ev) => {
        const r = ev.currentTarget.getBoundingClientRect();
        popup(r.left, r.bottom + 4, [
            { id: 'newfolder', label: 'New folder', icon: 'newfolder', run: actions.newfolder },
            { id: 'upload', label: 'Upload files', icon: 'upload', run: actions.upload },
            { id: 'uploadFolder', label: 'Upload folder', icon: 'folder', run: actions.uploadFolder },
        ]);
    };
    $('#emptyTrashBtn').onclick = actions.emptyTrash;
    $('#menuBtn').onclick = () => document.body.classList.toggle('nav-open');
    $('#scrim').onclick = () => document.body.classList.remove('nav-open');
    $$('.nav-item').forEach(a => a.addEventListener('click', () => document.body.classList.remove('nav-open')));
    $('#userBtn').onclick = (ev) => {
        const r = ev.currentTarget.getBoundingClientRect();
        popup(r.right - 180, r.bottom + 4, [
            api.session.user.is_admin && { id: 'admin', label: 'FlyNAS admin', icon: 'drive', run: () => { location.href = '/'; } },
            { id: 'logout', label: 'Log out', icon: 'close', run: async () => { await api.logout().catch(() => {}); location.reload(); } },
        ]);
    };
    $('#upPauseAll').onclick = () => up.pauseAll(!up.globalPaused);
    $('#upClear').onclick = () => up.clearDone();
    $('#upToggle').onclick = () => $('#uploads').classList.toggle('collapsed');
    $('#phoneSelect').onclick = () => { if (S.sel.size) clearSel(); else if (S.entries.length) setFocus(0, { toggle: true }); };
    matchMedia('(max-width: 720px)').addEventListener('change', () => { renderList(); detailsFor = null; renderDetails(); });
    bindList(); bindDrop(); bindViewer();
}

let started = false;
async function start() {
    try { await api.loadSession(); }
    catch (e) { if (e.tag === 'unauthorized') return showLogin(); $('#boot').textContent = `Cannot reach Drive: ${errMsg(e)}`; return; }
    $('#boot')?.remove();
    $('#login').hidden = true;
    $('#app').hidden = false;
    $('#userBtn').textContent = api.session.user.username.slice(0, 1).toUpperCase();
    $('#userBtn').title = api.session.user.username;
    if (started) { load(); return; }
    started = true;
    bindChrome();
    up.onChange((items, it, what) => {
        renderUploads(items);
        if (it && (it.state === 'done' || what === 'thumb')) {
            const dir = parentPath(it.entry.path);
            if (S.view === 'files' && dir === S.path) scheduleRefresh(); else loadUsage();
        }
    });
    await up.restore();
    await load();
    loadUsage();
    takeShared();
    if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js', { scope: './' }).catch(() => {});
}

window.__drive = { S, up, api, load };   // for tools/uitest
start();
