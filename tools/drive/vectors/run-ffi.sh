#!/bin/sh
# run-ffi.sh — run check_ffi.lua on h2dev against the deployed
# lua/drive/chunker.lua + libfastcdc.so (bin/deploy first).
set -e
D=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$D/../../.." && pwd)
. "$REPO/bin/_common.sh"
rsh 'mkdir -p /tmp/drive-vectors'
vssh 'cat > /tmp/drive-vectors/check_ffi.lua' < "$D/check_ffi.lua"
vssh 'cat > /tmp/drive-vectors/vectors.txt' < "$D/vectors.txt"
rsh 'cd /tmp/drive-vectors && luajit check_ffi.lua vectors.txt'
