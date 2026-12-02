// Previews with the browser's own viewers (storage-design.md §7): <img>,
// <video>/<audio> (Range from the server), PDF through pdf.js from a
// fetched blob (never an iframe on the content URL: drive-api.md §7.1
// sandboxes content responses), text/Markdown/code fetched and shown as
// text. HEIC etc. use the client-made 2048 px thumbnail.
import { contentUrl, thumbUrl } from './api.js';
import { markdown } from './md.js';

const TEXT_MAX = 1 << 20;
const CODE = /\.(c|h|cc|cpp|hpp|cxx|rs|go|py|rb|lua|js|mjs|ts|tsx|jsx|java|kt|swift|sh|bash|zsh|csh|pl|php|sql|css|scss|html|htm|xml|yaml|yml|toml|ini|conf|cfg|json|txt|log|csv|tsv|diff|patch|make|mk|cmake|dockerfile|gitignore|env|svg)$/i;
const PLAIN = /^(readme|license|copying|makefile|dockerfile|changelog|authors|todo)$/i;

export function kindOf(e) {
    if (e.tag !== 'file') return 'none';
    const m = e.mime || '', n = e.name.toLowerCase();
    if (/^image\/(jpeg|png|gif|webp|avif|bmp|svg\+xml|x-icon|vnd\.microsoft\.icon)$/.test(m)) return 'image';
    if (/^image\//.test(m) || /\.(heic|heif|tiff?|cr2|nef|arw|dng|raf|orf)$/.test(n)) return (e.thumbnails || []).length ? 'thumbimage' : 'none';
    if (/^video\//.test(m)) return 'video';
    if (/^audio\//.test(m)) return 'audio';
    if (m === 'application/pdf' || n.endsWith('.pdf')) return 'pdf';
    if (/\.(md|markdown)$/.test(n) || m === 'text/markdown') return 'markdown';
    if (/^text\//.test(m) || /json|javascript|xml|x-sh|x-lua|x-python|yaml|toml/.test(m) || CODE.test(n) || PLAIN.test(n)) return 'text';
    return 'none';
}

const el = (tag, cls, text) => { const x = document.createElement(tag); if (cls) x.className = cls; if (text != null) x.textContent = text; return x; };

async function fetchText(e) {
    const res = await fetch(contentUrl(e.id, { rev: e.rev }), { credentials: 'same-origin', headers: { Range: `bytes=0-${TEXT_MAX - 1}` } });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const buf = await res.arrayBuffer();
    return { text: new TextDecoder('utf-8', { fatal: false }).decode(buf), truncated: e.size > buf.byteLength };
}

let pdfjs = null;
async function loadPdfjs() {
    if (!pdfjs) {
        const base = new URL('../vendor/pdfjs-4.10.38/', import.meta.url);
        pdfjs = await import(new URL('pdf.min.js', base).href);
        pdfjs.GlobalWorkerOptions.workerSrc = new URL('pdf.worker.min.js', base).href;
    }
    return pdfjs;
}

async function renderPdf(box, e, signal) {
    const lib = await loadPdfjs();
    const res = await fetch(contentUrl(e.id, { rev: e.rev }), { credentials: 'same-origin', signal });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = new Uint8Array(await res.arrayBuffer());
    const doc = await lib.getDocument({ data, isEvalSupported: false, enableXfa: false }).promise;
    const pages = el('div', 'pdf-pages');
    pages.dataset.pages = doc.numPages;
    box.append(pages);
    const width = Math.max(200, box.clientWidth - 24);
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    // render lazily as pages scroll into view
    const io = new IntersectionObserver((ents) => {
        for (const en of ents) {
            if (!en.isIntersecting || en.target.dataset.done) continue;
            en.target.dataset.done = '1';
            const n = +en.target.dataset.page;
            doc.getPage(n).then(p => {
                const v1 = p.getViewport({ scale: 1 });
                const vp = p.getViewport({ scale: (width / v1.width) * dpr });
                const c = en.target;
                c.width = vp.width; c.height = vp.height;
                c.style.width = `${vp.width / dpr}px`;
                return p.render({ canvasContext: c.getContext('2d'), viewport: vp }).promise;
            }).then(() => { en.target.dataset.rendered = '1'; }).catch(() => {});
        }
    }, { root: null, rootMargin: '400px' });
    for (let n = 1; n <= doc.numPages; n++) {
        const c = el('canvas', 'pdf-page');
        c.dataset.page = n;
        c.width = width; c.height = Math.round(width * 1.3);
        c.style.width = `${width}px`;
        pages.append(c);
        io.observe(c);
    }
    return () => { io.disconnect(); doc.destroy(); };
}

/**
 * Render a preview of entry e into box. Returns a cleanup function.
 * opts.full: full-screen viewer (autoplay off, larger media).
 */
export function renderPreview(box, e, opts = {}) {
    box.replaceChildren();
    const kind = kindOf(e);
    const ctrl = new AbortController();
    let cleanup = () => {};
    const msg = (t) => box.replaceChildren(el('div', 'preview-msg', t));
    box.dataset.kind = kind;
    if (kind === 'image' || kind === 'thumbimage') {
        const img = el('img', 'preview-img');
        img.alt = e.name;
        img.decoding = 'async';
        img.src = kind === 'image' ? contentUrl(e.id, { rev: e.rev }) : thumbUrl(e, (e.thumbnails || []).includes(2048) ? 2048 : 256);
        img.onerror = () => msg('Cannot show this image.');
        box.append(img);
    } else if (kind === 'video' || kind === 'audio') {
        const m = el(kind, 'preview-media');
        m.controls = true;
        m.preload = 'metadata';
        if (kind === 'video') {
            m.playsInline = true;
            if ((e.thumbnails || []).length) m.poster = thumbUrl(e, 256);
        }
        m.src = contentUrl(e.id, { rev: e.rev });
        m.onerror = () => msg(`This browser cannot play this ${kind} format.`);
        box.append(m);
        cleanup = () => { m.pause(); m.removeAttribute('src'); m.load(); };
    } else if (kind === 'pdf') {
        msg('Loading PDF…');
        let inner = () => {};
        renderPdf(box, e, ctrl.signal).then(c => { box.querySelector('.preview-msg')?.remove(); inner = c; })
            .catch(err => { if (!ctrl.signal.aborted) msg(`Cannot show this PDF (${err.message}).`); });
        cleanup = () => inner();
    } else if (kind === 'text' || kind === 'markdown') {
        msg('Loading…');
        fetchText(e).then(({ text, truncated }) => {
            if (ctrl.signal.aborted) return;
            box.replaceChildren();
            if (kind === 'markdown') {
                const d = el('div', 'preview-md');
                d.innerHTML = markdown(text);
                box.append(d);
            } else {
                const pre = el('pre', 'preview-text');
                pre.textContent = text;
                box.append(pre);
            }
            if (truncated) box.append(el('div', 'preview-msg', `Showing the first ${TEXT_MAX >> 20} MiB.`));
        }).catch(err => { if (!ctrl.signal.aborted) msg(`Cannot load (${err.message}).`); });
    } else if (e.tag === 'folder') {
        msg('Folder');
    } else {
        msg('No preview for this file type.');
    }
    return () => { ctrl.abort(); cleanup(); };
}
