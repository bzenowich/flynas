#!/bin/sh
# run.sh [gen] — build the vector checker on the host (cc) and check the C
# FastCDC + BLAKE3 against vectors.txt; `gen` first regenerates vectors.txt
# from spec.txt (only when the spec changes: the expected values are protocol).
# Also runs the independent Python reference chunker (ref_cdc.py) when
# python3 is present. The LuaJIT FFI check runs on h2dev: check_ffi.lua.
set -e
D=$(cd "$(dirname "$0")" && pwd)
SRC=$D/../../../overlay/usr/local/flynas/src
OUT=${TMPDIR:-/tmp}/drive-vectors.$$
B3="$SRC/blake3/blake3.c $SRC/blake3/blake3_dispatch.c $SRC/blake3/blake3_portable.c"
DEF="-DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2 -DBLAKE3_NO_AVX512 -DBLAKE3_USE_NEON=0"
CCMD="${CC:-cc} -O2 -Wall -Wno-unused-variable -I$SRC/fastcdc -I$SRC/blake3 $DEF -o $OUT $D/vectors.c $SRC/fastcdc/fastcdc.c $B3"
if command -v flock >/dev/null 2>&1 && [ -d /tmp/claude-1000 ]; then
    flock /tmp/claude-1000/build.lock $CCMD
else
    $CCMD
fi
trap 'rm -f $OUT' EXIT
if [ "${1:-}" = gen ]; then
    $OUT gen "$D/spec.txt" > "$D/vectors.txt.tmp"
    mv "$D/vectors.txt.tmp" "$D/vectors.txt"
fi
$OUT check "$D/vectors.txt"
if command -v python3 >/dev/null 2>&1; then
    python3 "$D/ref_cdc.py" "$D/vectors.txt" "$SRC/fastcdc/fastcdc_gear.h"
fi
