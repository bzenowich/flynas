#!/bin/sh
# build.sh [OUT] — build libblake3.so (BLAKE3 1.5.4, vendored from the
# upstream C sources, CC0/Apache-2.0) for the Drive upload path, which
# loads it with ffi.load("blake3").
#   On the box (h2dev, x86_64):  sh build.sh /usr/local/lib/libblake3.so
#   Cross (Pi, aarch64):         CC=.../tools/host/ubin/cc ARCH=aarch64 sh build.sh OUT
# aarch64 gets the NEON kernel (~300 MB/s per A72 core). x86_64 builds the
# portable code only: it is the dev VM, and the SSE/AVX kernels need their
# .S files, which are not vendored.
set -e
cd "$(dirname "$0")"
OUT=${1:-./libblake3.so}
CC=${CC:-cc}
ARCH=${ARCH:-$(uname -m)}
SRC="blake3.c blake3_dispatch.c blake3_portable.c"
DEF="-DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2 -DBLAKE3_NO_AVX512"
case $ARCH in
aarch64|arm64) SRC="$SRC blake3_neon.c"; DEF="$DEF -DBLAKE3_USE_NEON=1" ;;
*) DEF="$DEF -DBLAKE3_USE_NEON=0" ;;
esac
$CC -O3 -fPIC -shared $DEF -o "$OUT.tmp" $SRC
mv "$OUT.tmp" "$OUT"
echo "built $OUT ($ARCH)"
