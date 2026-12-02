// Small, safe Markdown renderer for previews: everything is HTML-escaped
// first, then a subset (headings, lists, quotes, code, emphasis, links) is
// turned into tags. Links only for http(s), mailto and relative targets.
const esc = (s) => s.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function inline(s) {
    const codes = [];
    s = s.replace(/`([^`]+)`/g, (_, c) => `\u0000${codes.push(c) - 1}\u0000`);
    s = esc(s);
    s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, (_, alt) => `[image: ${alt}]`);
    s = s.replace(/\[([^\]]+)\]\(([^)\s]+)[^)]*\)/g, (m, text, href) => {
        const h = href.replace(/&amp;/g, '&');
        if (!/^(https?:|mailto:|#|\/|\.\/|[\w-]+(\/|\.|$))/i.test(h) || /^javascript:/i.test(h)) return text;
        return `<a href="${esc(h)}" target="_blank" rel="noopener noreferrer">${text}</a>`;
    });
    s = s.replace(/\*\*([^*]+)\*\*|__([^_]+)__/g, (_, a, b) => `<strong>${a || b}</strong>`);
    s = s.replace(/(^|[^*\w])\*([^*\s][^*]*)\*/g, '$1<em>$2</em>').replace(/(^|\W)_([^_\s][^_]*)_(?=\W|$)/g, '$1<em>$2</em>');
    s = s.replace(/~~([^~]+)~~/g, '<del>$1</del>');
    return s.replace(/\u0000(\d+)\u0000/g, (_, i) => `<code>${esc(codes[+i])}</code>`);
}

export function markdown(src) {
    const lines = src.replace(/\r\n?/g, '\n').split('\n');
    const out = [];
    let i = 0;
    while (i < lines.length) {
        const l = lines[i];
        let m;
        if (/^```/.test(l)) {
            const body = [];
            for (i++; i < lines.length && !/^```/.test(lines[i]); i++) body.push(lines[i]);
            i++;
            out.push(`<pre><code>${esc(body.join('\n'))}</code></pre>`);
        } else if ((m = /^(#{1,6})\s+(.*)$/.exec(l))) {
            out.push(`<h${m[1].length}>${inline(m[2])}</h${m[1].length}>`); i++;
        } else if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(l)) {
            out.push('<hr>'); i++;
        } else if (/^>\s?/.test(l)) {
            const body = [];
            for (; i < lines.length && /^>\s?/.test(lines[i]); i++) body.push(lines[i].replace(/^>\s?/, ''));
            out.push(`<blockquote>${markdown(body.join('\n'))}</blockquote>`);
        } else if (/^\s*([-*+]|\d+[.)])\s+/.test(l)) {
            const ordered = /^\s*\d/.test(l);
            const body = [];
            for (; i < lines.length && /^\s*([-*+]|\d+[.)])\s+/.test(lines[i]); i++) {
                const t = lines[i].replace(/^\s*([-*+]|\d+[.)])\s+/, '');
                const task = /^\[( |x)\]\s+/i.exec(t);
                body.push(`<li>${task ? `<input type="checkbox" disabled${task[1] !== ' ' ? ' checked' : ''}> ` + inline(t.slice(task[0].length)) : inline(t)}</li>`);
            }
            out.push(ordered ? `<ol>${body.join('')}</ol>` : `<ul>${body.join('')}</ul>`);
        } else if (/^\s*\|.*\|\s*$/.test(l) && i + 1 < lines.length && /^\s*\|?\s*:?-+/.test(lines[i + 1])) {
            const row = (r, tag) => '<tr>' + r.trim().replace(/^\||\|$/g, '').split('|').map(c => `<${tag}>${inline(c.trim())}</${tag}>`).join('') + '</tr>';
            const rows = [row(l, 'th')];
            for (i += 2; i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i]); i++) rows.push(row(lines[i], 'td'));
            out.push(`<table>${rows.join('')}</table>`);
        } else if (!l.trim()) {
            i++;
        } else {
            const body = [];
            for (; i < lines.length && lines[i].trim() && !/^(#{1,6}\s|```|>|\s*([-*+]|\d+[.)])\s+)/.test(lines[i]); i++) body.push(lines[i]);
            out.push(`<p>${inline(body.join('\n'))}</p>`);
        }
    }
    return out.join('\n');
}
