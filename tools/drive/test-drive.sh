#!/bin/sh
# test-drive.sh [h2dev|pi] — functional test of the Drive data path
# (tus upload, interrupted PATCH + resume, BLAKE3 check, download, Range,
# client-claimed blake3, termination). Makes a throwaway session with
# mksession.sh and deletes it afterwards. h2dev goes through an ssh tunnel
# (port 19444); the Pi is reached directly over the LAN.
set -e
cd "$(dirname "$0")"
TARGET=${1:-h2dev}
REPO=$(cd ../.. && pwd)
T=""
TOK=$(sh mksession.sh "$TARGET")
[ -n "$TOK" ] || { echo "no session"; exit 1; }
cleanup() {
    sh mksession.sh "$TARGET" del "$TOK" || true
    [ -n "$T" ] && kill "$T" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
if [ "$TARGET" = h2dev ]; then
    . "$REPO/bin/_common.sh"
    PORT=${DRIVE_PORT:-19444}
    # shellcheck disable=SC2086
    ssh $VM_SSH_OPTS -o ExitOnForwardFailure=yes -N -L "$PORT:localhost:443" "$VM_TARGET" & T=$!
    sleep 3
    BASE=https://localhost:$PORT
else
    BASE=https://${PI_HOST:-192.168.25.194}
fi
python3 tus.py test "$BASE" "$TOK" ${SIZE:+--size $SIZE}
