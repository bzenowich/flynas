// Client-side thumbnails (docs/drive-api.md §8): 256 px for the grid and
// list, plus a 2048 px preview for image formats browsers generally can't
// show (HEIC/HEIF/TIFF), when this browser can decode them. Video: a frame
// from a <video>. Uploaded as WebP (JPEG where the canvas can't encode WebP).
import { putThumbnail } from './api.js';

const LIMIT = { 256: 64 * 1024, 2048: 1024 * 1024 };
const FOREIGN = /^image\/(heic|heif|tiff)$|\.(heic|heif|tif|tiff)$/i;

function canvasOf(w, h) {
    if (typeof OffscreenCanvas !== 'undefined') return new OffscreenCanvas(w, h);
    const c = document.createElement('canvas');
    c.width = w; c.height = h;
    return c;
}
function toBlob(c, type, q) {
    if (c.convertToBlob) return c.convertToBlob({ type, quality: q });
    return new Promise(r => c.toBlob(r, type, q));
}

async function encode(src, sw, sh, size) {
    const k = Math.min(1, size / Math.max(sw, sh));
    const w = Math.max(1, Math.round(sw * k)), h = Math.max(1, Math.round(sh * k));
    const c = canvasOf(w, h);
    const g = c.getContext('2d');
    g.imageSmoothingQuality = 'high';
    g.drawImage(src, 0, 0, w, h);
    for (const q of [0.82, 0.7, 0.55, 0.4, 0.25]) {
        let b = await toBlob(c, 'image/webp', q);
        if (!b || b.type !== 'image/webp') b = await toBlob(c, 'image/jpeg', q);
        if (b && b.size <= LIMIT[size]) return b;
    }
    return null;
}

async function imageSource(file) {
    try { return await createImageBitmap(file, { imageOrientation: 'from-image' }); }
    catch {
        // Safari < 17 lacks createImageBitmap for some types: go through <img>
        const url = URL.createObjectURL(file);
        try {
            const img = new Image();
            img.decoding = 'async';
            img.src = url;
            await img.decode();
            return img;
        } finally { setTimeout(() => URL.revokeObjectURL(url), 1000); }
    }
}

function videoFrame(file) {
    return new Promise((ok, fail) => {
        const v = document.createElement('video');
        const url = URL.createObjectURL(file);
        const done = (f) => { v.removeAttribute('src'); v.load(); URL.revokeObjectURL(url); f(); };
        const timer = setTimeout(() => done(() => fail(new Error('video timeout'))), 15000);
        v.muted = true; v.playsInline = true; v.preload = 'auto';
        v.onloadedmetadata = () => { v.currentTime = Math.min(1, (v.duration || 0) / 10); };
        v.onseeked = () => {
            clearTimeout(timer);
            const c = canvasOf(v.videoWidth, v.videoHeight);
            c.getContext('2d').drawImage(v, 0, 0);
            done(() => ok(c));
        };
        v.onerror = () => { clearTimeout(timer); done(() => fail(new Error('video decode'))); };
        v.src = url;
    });
}

/** Make and upload thumbnails for an uploaded file; returns the sizes stored. */
export async function makeThumbnails(file, entry) {
    const isVideo = /^video\//.test(file.type || entry.mime);
    const src = isVideo ? await videoFrame(file) : await imageSource(file);
    const sw = src.width || src.videoWidth, sh = src.height || src.videoHeight;
    if (!sw || !sh) return [];
    const sizes = [256];
    if (!isVideo && (FOREIGN.test(file.type || '') || FOREIGN.test(file.name))) sizes.push(2048);
    const stored = [];
    for (const size of sizes) {
        const b = await encode(src, sw, sh, size);
        if (!b) continue;
        await putThumbnail(entry, size, b);
        stored.push(size);
    }
    if (src.close) src.close();
    return stored;
}
