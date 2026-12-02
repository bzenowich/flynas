// Minimal IndexedDB helper: one database, stores 'queue' (upload queue,
// keyPath 'key') and 'share' (files handed over by the share target).
const DB = 'flynas-drive';
let dbp = null;

export function open() {
    if (dbp) return dbp;
    dbp = new Promise((ok, fail) => {
        const r = indexedDB.open(DB, 1);
        r.onupgradeneeded = () => {
            const db = r.result;
            if (!db.objectStoreNames.contains('queue')) db.createObjectStore('queue', { keyPath: 'key' });
            if (!db.objectStoreNames.contains('share')) db.createObjectStore('share', { keyPath: 'key' });
        };
        r.onsuccess = () => ok(r.result);
        r.onerror = () => fail(r.error);
    });
    return dbp;
}

function tx(store, mode, fn) {
    return open().then(db => new Promise((ok, fail) => {
        const t = db.transaction(store, mode);
        const s = t.objectStore(store);
        let result;
        const r = fn(s);
        if (r) r.onsuccess = () => { result = r.result; };
        t.oncomplete = () => ok(result);
        t.onerror = () => fail(t.error);
        t.onabort = () => fail(t.error || new Error('aborted'));
    }));
}

export const put = (store, value) => tx(store, 'readwrite', s => s.put(value));
export const get = (store, key) => tx(store, 'readonly', s => s.get(key));
export const del = (store, key) => tx(store, 'readwrite', s => s.delete(key));
export const all = (store) => tx(store, 'readonly', s => s.getAll());
