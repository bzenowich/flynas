#!/bin/sh
# build-arm.sh [OUT] — cross-build a static flcrypt for the Pi (aarch64)
# with the arm64 port's toolchain; also builds the host test binary.
#   sh build-arm.sh /tmp/flcrypt   then copy it to the Pi's /usr/local/sbin
set -e
cd "$(dirname "$0")"
T=$(cd ../../../../../../tools && pwd)
OUT=${1:-./flcrypt.arm64}
R=$T/sysroot
$T/host/ubin/cc -O2 -Wall -Wextra -static -I$R/usr/include/priv -o "$OUT" \
    flcrypt.c -L$R/usr/lib/priv -lprivate_crypto -ldevmapper -lprop -lutil \
    -lpthread 2>&1 | grep -v 'fuse-ld' || true
test -x "$OUT"
echo "built $OUT"
