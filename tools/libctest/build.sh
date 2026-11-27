#!/bin/sh
# Cross-build the libc string tests for aarch64 DragonFly, statically,
# against the libc.a in LIBCDIR (default: the sysroot's), into OUT.
#   tools/libctest/build.sh OUT [LIBCDIR] [SUFFIX]
# Also a dynamic strtest (against the sysroot's libc.so) and, with the
# new libc's objdir, strbench-or (upstream memcpy variants side by side).
set -e
D="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$D/../.." && pwd)"
CC="$REPO/tools/host/ubin/cc"
OUT="${1:?OUT dir}"; LIBCDIR="${2:-$REPO/tools/sysroot/usr/lib}"; SFX="${3:-}"
mkdir -p "$OUT"
CF="-O2 -fno-builtin -Wall"
$CC -static $CF -L"$LIBCDIR" -o "$OUT/strtest$SFX" "$D/strtest.c"
$CC -static $CF -L"$LIBCDIR" -o "$OUT/strbench$SFX" "$D/strbench.c"
if [ -z "$SFX" ] || [ "$SFX" = -new ]; then
    $CC $CF -o "$OUT/strtest-dyn" "$D/strtest.c"
    OR="$REPO/../dragonfly/contrib/arm-optimized-routines/string/aarch64"
    $CC -c -o "$OUT/or-gp.o" "$OR/memcpy.S"
    $CC -c -o "$OUT/or-simd.o" "$OR/memcpy-advsimd.S"
    $CC -static $CF -DOR_VARIANTS -L"$LIBCDIR" -o "$OUT/strbench-or" "$D/strbench.c" "$OUT/or-gp.o" "$OUT/or-simd.o"
fi
