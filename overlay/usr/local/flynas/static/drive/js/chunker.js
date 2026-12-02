// Drive chunker/hasher over chunker.wasm (FastCDC + BLAKE3,
// docs/drive-api.md §9). No DOM: used by chunk-worker.js in the browser
// and by tools/uitest/test-drive-wasm.mjs under node.

const HEX = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, '0'));

export function toHex(u8) {
    let s = '';
    for (let i = 0; i < u8.length; i++) s += HEX[u8[i]];
    return s;
}

export class Chunker {
    /** @param {WebAssembly.Instance} inst */
    constructor(inst) {
        this.x = inst.exports;
        this.mem = this.x.memory;
        this.cap = this.x.dw_in_cap();
    }

    static async create(wasmBytesOrModule) {
        const mod = wasmBytesOrModule instanceof WebAssembly.Module
            ? wasmBytesOrModule : await WebAssembly.compile(wasmBytesOrModule);
        return new Chunker(await WebAssembly.instantiate(mod, {}));
    }

    begin(wantFileHash = false) {
        this.x.dw_begin(wantFileHash ? 1 : 0);
        this.chunks = [];
        this.offset = 0;
    }

    _records(n) {
        const out = new Uint8Array(this.mem.buffer, this.x.dw_out(), n * 36);
        for (let i = 0; i < n; i++) {
            const r = out.subarray(i * 36, i * 36 + 36);
            const len = r[32] | (r[33] << 8) | (r[34] << 16) | (r[35] << 24);
            this.chunks.push([toHex(r.subarray(0, 32)), len >>> 0]);
        }
        return n;
    }

    /** Feed bytes (any length); returns the number of chunks completed. */
    push(u8) {
        let done = 0;
        for (let o = 0; o < u8.length; o += this.cap) {
            const part = u8.subarray(o, Math.min(u8.length, o + this.cap));
            new Uint8Array(this.mem.buffer, this.x.dw_in(), part.length).set(part);
            done += this._records(this.x.dw_feed(part.length));
        }
        this.offset += u8.length;
        return done;
    }

    /** End of input: {chunks: [[hex, len], ...], contentHash, fileHash}. */
    end() {
        this._records(this.x.dw_end());
        const d = new Uint8Array(this.mem.buffer, this.x.dw_digest(), 64);
        return { size: this.offset, chunks: this.chunks,
            contentHash: toHex(d.subarray(0, 32)), fileHash: toHex(d.subarray(32, 64)) };
    }

    /** BLAKE3-256 hex of up to cap bytes (one-shot). */
    hash(u8) {
        new Uint8Array(this.mem.buffer, this.x.dw_in(), u8.length).set(u8);
        this.x.dw_hash(u8.length);
        return toHex(new Uint8Array(this.mem.buffer, this.x.dw_digest(), 32));
    }
}

// Test-vector input generator (drive-api.md §9.4): segments
// ['prng', seed, skip, len] | ['fill', byte, len].
export function vectorInput(segments) {
    const total = segments.reduce((a, s) => a + s[s.length - 1], 0);
    const out = new Uint8Array(total);
    let o = 0;
    for (const s of segments) {
        if (s[0] === 'fill') { out.fill(s[1], o, o + s[2]); o += s[2]; continue; }
        const [, seed, skip, len] = s;
        const words = Math.ceil((skip + len) / 4);
        const buf = new Uint8Array(words * 4);
        const dv = new DataView(buf.buffer);
        let x = seed >>> 0;
        for (let i = 0; i < words; i++) {
            x ^= x << 13; x ^= x >>> 17; x ^= x << 5; x >>>= 0;
            dv.setUint32(i * 4, x, true);
        }
        out.set(buf.subarray(skip, skip + len), o);
        o += len;
    }
    return out;
}

export function parseVectors(text) {
    const vs = [];
    let v = null;
    for (const raw of text.split('\n')) {
        const line = raw.trim();
        if (!line || line.startsWith('#')) continue;
        const w = line.split(/\s+/);
        if (w[0] === 'vector') v = { name: w[1], segments: [], chunks: [] };
        else if (w[0] === 'prng') v.segments.push(['prng', +w[1], +w[2], +w[3]]);
        else if (w[0] === 'fill') v.segments.push(['fill', +w[1], +w[2]]);
        else if (w[0] === 'size') v.size = +w[1];
        else if (w[0] === 'chunk') v.chunks.push([w[3], +w[2]]);
        else if (w[0] === 'manifest') v.manifest = w[1];
        else if (w[0] === 'file') v.file = w[1];
        else if (w[0] === 'end') { vs.push(v); v = null; }
    }
    return vs;
}
