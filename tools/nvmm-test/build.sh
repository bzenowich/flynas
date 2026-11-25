#!/bin/sh
# Cross-build the NVMM test programs as static aarch64 DragonFly binaries.
# The nvmm headers come from the fork (the sysroot may predate aarch64 NVMM).
set -e
D=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$D/../.." && pwd)
CC="$REPO/tools/host/ubin/cc"
[ -x "$CC" ] || { echo "no $CC: run bin/arm-world once" >&2; exit 1; }
for p in s2test libtest; do
	"$CC" -O2 -Wall -static -idirafter "$REPO/../dragonfly/sys" \
	    -o "$D/$p" "$D/$p.c" -lnvmm -lm
done
