#!/bin/sh
# build.sh [OUT] — build libfastcdc.so, the Drive FastCDC chunker
# (docs/drive-api.md §9), loaded by lua/drive/chunker.lua with
# ffi.load("fastcdc").
#   On the box (h2dev, x86_64):  sh build.sh /usr/local/lib/libfastcdc.so
#   Cross (Pi, aarch64):         CC=.../tools/host/ubin/cc sh build.sh OUT
#   Host (Linux, tests):         sh build.sh /tmp/libfastcdc.so
# The source is freestanding (no libc), so the browser build is just
#   clang --target=wasm32 -O2 -nostdlib -c fastcdc.c
# linked with BLAKE3 by the UI's WASM build script.
set -e
cd "$(dirname "$0")"
OUT=${1:-./libfastcdc.so}
CC=${CC:-cc}
$CC -O3 -fPIC -shared -Wall -o "$OUT.tmp" fastcdc.c
mv "$OUT.tmp" "$OUT"
echo "built $OUT"
