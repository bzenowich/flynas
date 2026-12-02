// /drive/v1 client (docs/drive-api.md): JSON RPC with the session cookie
// and X-CSRF-Token, error tags, retry with backoff for 429/5xx/network.
export const BASE = '/drive/v1';

export class ApiError extends Error {
    constructor(status, tag, message, extra) {
        super(message || tag);
        this.status = status; this.tag = tag; this.extra = extra || {};
    }
}

let csrf = null;
export let session = null;

const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const retryable = (e) => !(e instanceof ApiError) || e.status === 429 || e.status >= 500;

async function errorOf(res) {
    let body = null;
    try { body = await res.json(); } catch { /* not JSON */ }
    const e = body && body.error;
    if (e && typeof e === 'object') return new ApiError(res.status, e.tag, e.message, e);
    return new ApiError(res.status, res.status === 401 ? 'unauthorized' : 'http_' + res.status,
        typeof e === 'string' ? e : res.statusText);
}

export async function loadSession() {
    const res = await fetch(BASE + '/session', { credentials: 'same-origin', cache: 'no-store' });
    if (!res.ok) throw await errorOf(res);
    session = await res.json();
    csrf = session.csrf;
    return session;
}

// Low-level request: refreshes the CSRF token once on 403 csrf; retries
// network errors, 429 and 5xx (honouring Retry-After) when opts.retry.
export async function request(method, path, { body, headers = {}, retry = 3, signal, raw = false } = {}) {
    for (let attempt = 0; ; attempt++) {
        try {
            const h = { ...headers };
            if (method !== 'GET' && method !== 'HEAD' && csrf) h['X-CSRF-Token'] = csrf;
            const res = await fetch(path.startsWith('/') ? path : BASE + '/' + path,
                { method, body, headers: h, credentials: 'same-origin', signal, cache: 'no-store' });
            if (res.ok || res.status === 304) return raw ? res : (res.status === 204 ? null : res.json());
            const err = await errorOf(res);
            if (err.status === 403 && err.tag === 'csrf' && attempt === 0) { await loadSession(); continue; }
            if (attempt < retry && retryable(err)) {
                const ra = +res.headers.get('Retry-After');
                await sleep(ra ? ra * 1000 : 500 * 2 ** attempt);
                continue;
            }
            throw err;
        } catch (e) {
            if (e.name === 'AbortError' || e instanceof ApiError) throw e;
            if (attempt >= retry) throw new ApiError(0, 'network', e.message || String(e));
            await sleep(500 * 2 ** attempt);
        }
    }
}

export const rpc = (endpoint, args = {}, opts = {}) =>
    request('POST', endpoint, { ...opts, body: JSON.stringify(args), headers: { 'Content-Type': 'application/json' } });

const q = (o) => Object.entries(o).filter(([, v]) => v != null && v !== false)
    .map(([k, v]) => `${k}=${encodeURIComponent(v === true ? 1 : v)}`).join('&');

export const contentUrl = (id, { rev, dl } = {}) => `${BASE}/files/content?${q({ id, rev, dl: dl ? 1 : null })}`;
export const thumbUrl = (e, size = 256) => `${BASE}/files/thumbnail?${q({ id: e.id, rev: e.rev, size })}`;
export const zipUrl = (ids, name) => `${BASE}/files/download_zip?${ids.map(i => 'id=' + encodeURIComponent(i)).join('&')}${name ? '&name=' + encodeURIComponent(name) : ''}`;

export async function listAll(args) {
    let r = await rpc('files/list', { limit: 2000, ...args });
    const entries = [...r.entries];
    while (r.has_more) {
        r = await rpc('files/list/continue', { cursor: r.cursor, limit: 2000 });
        entries.push(...r.entries);
    }
    return { entries, cursor: r.cursor };
}

export async function login(username) { return plainPost('/api/login', { username }); }
export async function loginVerify(login_token, code) { return plainPost('/api/login/verify', { login_token, code }); }
export async function logout() { return plainPost('/api/logout', {}); }
async function plainPost(url, obj) {
    const res = await fetch(url, { method: 'POST', body: JSON.stringify(obj), credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json' } });
    let body = {};
    try { body = await res.json(); } catch { /* empty */ }
    if (!res.ok) throw new ApiError(res.status, 'login', typeof body.error === 'string' ? body.error : 'login failed');
    return body;
}

export function putChunk(uploadId, hash, blob, signal) {
    return request('PUT', `upload/${encodeURIComponent(uploadId)}/chunk/${hash}`,
        { body: blob, headers: { 'Content-Type': 'application/octet-stream' }, signal, retry: 5 });
}

export function putThumbnail(e, size, blob) {
    return request('PUT', `files/thumbnail?${q({ id: e.id, rev: e.rev, size })}`,
        { body: blob, headers: { 'Content-Type': blob.type } });
}

export function putContent(path, blob, { mode = 'add', autorename = true, mtime } = {}) {
    return request('PUT', `files/content?${q({ path, mode, autorename: autorename ? 1 : 0, mtime })}`,
        { body: blob, headers: { 'Content-Type': 'application/octet-stream' } });
}
