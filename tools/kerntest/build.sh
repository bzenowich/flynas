#!/bin/sh
# Cross-build the kernel test tools as static aarch64 DragonFly binaries.
#   kqudata  EVFILT_USER udata regression test (exit 0 = pass)
#   dtrim    delete a byte range of a slice (DAIOCTRIM, slice-relative)
#   blkpat   write/verify a per-block pattern, report MB/s
set -e
D=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$D/../.." && pwd)
CC="$REPO/tools/host/ubin/cc"
[ -x "$CC" ] || { echo "no $CC: run bin/arm-world once" >&2; exit 1; }
for p in kqudata dtrim blkpat; do
	"$CC" -O2 -Wall -static -idirafter "$REPO/../dragonfly/sys" \
	    -o "$D/$p" "$D/$p.c"
done
