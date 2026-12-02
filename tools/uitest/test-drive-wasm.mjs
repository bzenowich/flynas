// Drive WASM chunker vs the shared test vectors (docs/drive-api.md §9.4),
// under node: every vector fed whole, in odd split sizes and (for the
// small ones) byte by byte. The headless-Chrome run of the same check
// plus the throughput figure is in test-drive-ui.mjs (WASM section).
//   node tools/uitest/test-drive-wasm.mjs
import { readFileSync } from 'fs';
import { fileURLToPath } from 'url';
import { dirname, join } from 'path';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '..', '..');
const static_ = join(repo, 'overlay/usr/local/flynas/static/drive');
const { Chunker, parseVectors, vectorInput } = await import(join(static_, 'js/chunker.js'));

const ch = await Chunker.create(readFileSync(join(static_, 'chunker.wasm')));
const vectors = parseVectors(readFileSync(join(repo, 'tools/drive/vectors/vectors.txt'), 'utf8'));
let fail = 0, n = 0;

function run(input, split) {
    ch.begin(true);
    if (split === 0) ch.push(input);
    else for (let o = 0; o < input.length; o += split) ch.push(input.subarray(o, o + split));
    return ch.end();
}

for (const v of vectors) {
    const input = vectorInput(v.segments);
    const splits = [0, 1048576, 65537, 4093, 262143];
    if (input.length <= 300000) splits.push(1, 7);
    for (const split of splits) {
        n++;
        const r = run(input, split);
        const errs = [];
        if (r.size !== v.size) errs.push(`size ${r.size} != ${v.size}`);
        if (JSON.stringify(r.chunks) !== JSON.stringify(v.chunks)) errs.push(`chunks differ (${r.chunks.length} vs ${v.chunks.length})`);
        if (r.contentHash !== v.manifest) errs.push('manifest differs');
        if (r.fileHash !== v.file) errs.push('file hash differs');
        if (errs.length) { fail++; console.log(`FAIL ${v.name} split=${split}: ${errs.join(', ')}`); }
    }
    console.log(`${v.name}: ${v.chunks.length} chunks ok`);
}
// one-shot hash = whole-file hash for inputs within one feed
const one = vectors.find(v => v.name === 'small-100k');
if (ch.hash(vectorInput(one.segments)) !== one.file) { fail++; console.log('FAIL dw_hash'); }
console.log(`${n - fail}/${n} vector runs passed`);
process.exit(fail ? 1 : 0);
