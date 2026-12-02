// Fixtures for the Drive UI tests: small files of each preview kind and
// pseudo-random binaries, written to a temp dir, with their expected
// content hashes from the same WASM chunker the UI uses.
import { mkdirSync, writeFileSync, readFileSync, existsSync, statSync } from 'fs';
import { deflateSync } from 'zlib';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';

const here = dirname(fileURLToPath(import.meta.url));
export const STATIC = join(here, '../../overlay/usr/local/flynas/static/drive');
const { Chunker, vectorInput } = await import(join(STATIC, 'js/chunker.js'));
const chunker = await Chunker.create(readFileSync(join(STATIC, 'chunker.wasm')));

export function contentHash(buf) {
    chunker.begin(false);
    for (let o = 0; o < buf.length; o += 8 << 20) chunker.push(buf.subarray(o, Math.min(buf.length, o + (8 << 20))));
    return chunker.end().contentHash;
}

const CRC = (() => { const t = new Uint32Array(256); for (let i = 0; i < 256; i++) { let c = i; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; t[i] = c >>> 0; } return t; })();
const crc32 = (b) => { let c = ~0; for (const x of b) c = CRC[(c ^ x) & 0xff] ^ (c >>> 8); return (~c) >>> 0; };
function png(w, h, seed) {
    const raw = Buffer.alloc((w * 3 + 1) * h);
    for (let y = 0; y < h; y++) {
        raw[y * (w * 3 + 1)] = 0;
        for (let x = 0; x < w; x++) {
            const o = y * (w * 3 + 1) + 1 + x * 3;
            raw[o] = (x * 255 / w + seed) & 255; raw[o + 1] = (y * 255 / h) & 255; raw[o + 2] = ((x ^ y) + seed * 7) & 255;
        }
    }
    const chunk = (type, data) => { const l = Buffer.alloc(4); l.writeUInt32BE(data.length); const td = Buffer.concat([Buffer.from(type), data]); const c = Buffer.alloc(4); c.writeUInt32BE(crc32(td)); return Buffer.concat([l, td, c]); };
    const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2;
    return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
}
function pdf(text) {
    const objs = ['<< /Type /Catalog /Pages 2 0 R >>', '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
        null, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'];
    const stream = `BT /F1 24 Tf 30 100 Td (${text}) Tj ET`;
    objs[3] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
    let out = '%PDF-1.4\n';
    const offs = [];
    objs.forEach((o, i) => { offs.push(out.length); out += `${i + 1} 0 obj\n${o}\nendobj\n`; });
    const x = out.length;
    out += `xref\n0 ${objs.length + 1}\n0000000000 65535 f \n` + offs.map(o => String(o).padStart(10, '0') + ' 00000 n \n').join('');
    out += `trailer\n<< /Size ${objs.length + 1} /Root 1 0 R >>\nstartxref\n${x}\n%%EOF\n`;
    return Buffer.from(out, 'latin1');
}
function wav(seconds = 2, rate = 8000) {
    const n = seconds * rate, b = Buffer.alloc(44 + n * 2);
    b.write('RIFF', 0); b.writeUInt32LE(36 + n * 2, 4); b.write('WAVE', 8); b.write('fmt ', 12); b.writeUInt32LE(16, 16);
    b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(rate, 24); b.writeUInt32LE(rate * 2, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34);
    b.write('data', 36); b.writeUInt32LE(n * 2, 40);
    for (let i = 0; i < n; i++) b.writeInt16LE(Math.round(8000 * Math.sin(i * 2 * Math.PI * 440 / rate)), 44 + i * 2);
    return b;
}
export function prng(seed, len) { return Buffer.from(vectorInput([['prng', seed, 0, len]]).buffer); }

/** Write the fixture set into dir; returns {name: {path, size, hash}}.
 *  seed varies the binaries so a run never dedups against an earlier one. */
export function makeFixtures(dir, { bigMB = 6, resumeMB = 40, tag = '', seed = 1 } = {}) {
    mkdirSync(dir, { recursive: true });
    const files = {
        'readme.md': Buffer.from(`# Drive test ${tag}\n\nSome *emphasis*, **bold** and \`code\`.\n\n- one\n- two\n\n<script>alert(1)</script>\n`),
        'notes.txt': Buffer.from(`plain text file ${tag}\nline two\n`),
        'photo.png': png(640, 480, 3),
        'second.png': png(320, 480, 90),
        'doc.pdf': pdf('Hello FlyNAS Drive'),
        'tone.wav': wav(2),
        'big.bin': prng((seed * 2 + 1) >>> 0, bigMB << 20),
        'resume.bin': prng((seed * 2 + 2) >>> 0, resumeMB << 20),
        'v2/notes.txt': Buffer.from(`plain text file ${tag} VERSION TWO\n`),
    };
    const out = {};
    for (const [name, buf] of Object.entries(files)) {
        const p = join(dir, name);
        mkdirSync(dirname(p), { recursive: true });
        if (!existsSync(p) || statSync(p).size !== buf.length || !readFileSync(p).equals(buf)) writeFileSync(p, buf);
        out[name] = { path: p, size: buf.length, hash: contentHash(new Uint8Array(buf.buffer, buf.byteOffset, buf.length)) };
    }
    return out;
}
