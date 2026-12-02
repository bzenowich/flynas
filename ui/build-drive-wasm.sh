#!/bin/sh
# Build the Drive chunker/hasher (FastCDC + BLAKE3, docs/drive-api.md §9)
# to WASM for the web UI: static/drive/chunker.wasm, used by
# static/drive/js/chunk-worker.js. Same C sources as the server
# (src/fastcdc, src/blake3 portable). Checked against the shared vectors by
# tools/uitest/test-drive-wasm.mjs.
#
# Requires: clang with the wasm32 target, wasm-ld (tools/lld if not
# installed system-wide). Wrap in flock /tmp/claude-1000/build.lock on the
# dev host (it overheats).
set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
SRC="$ROOT/../overlay/usr/local/flynas/src"
OUT="$ROOT/../overlay/usr/local/flynas/static/drive/chunker.wasm"

if ! command -v wasm-ld >/dev/null 2>&1; then
    # tools/lld ships wasm-ld-18 only; clang looks for plain wasm-ld
    mkdir -p "$ROOT/../tools/lld/bin"
    ln -sf ../usr/bin/wasm-ld-18 "$ROOT/../tools/lld/bin/wasm-ld"
    export PATH="$ROOT/../tools/lld/bin:$ROOT/../tools/lld/usr/bin:$PATH"
fi

mkdir -p "$(dirname "$OUT")"
clang \
    --target=wasm32 \
    -O3 \
    -nostdlib \
    -mbulk-memory \
    -Wall -Wno-unused-variable -Wno-unused-function \
    -isystem "$ROOT/drive/include" \
    -I "$SRC/blake3" -I "$SRC/fastcdc" \
    -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2 -DBLAKE3_NO_AVX512 \
    -DBLAKE3_USE_NEON=0 -DBLAKE3_ATOMICS=0 \
    -Wl,--no-entry \
    -Wl,--strip-all \
    -Wl,--initial-memory=4194304 \
    -o "$OUT.tmp" \
    "$ROOT/drive/chunker_wasm.c" \
    "$SRC/fastcdc/fastcdc.c" \
    "$SRC/blake3/blake3.c" \
    "$SRC/blake3/blake3_dispatch.c" \
    "$SRC/blake3/blake3_portable.c"
mv "$OUT.tmp" "$OUT"
echo "built: $OUT ($(stat -c %s "$OUT") bytes)"
