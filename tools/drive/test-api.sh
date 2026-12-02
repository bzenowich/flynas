#!/bin/sh
# test-api.sh [h2dev|pi] [test_api.py options] — the /drive/v1 contract
# test (test_api.py) as two throwaway users (drive-apitest, drive-apitest2;
# created on first use, sessions deleted afterwards). h2dev goes through an
# ssh tunnel (port 19445); the Pi is reached directly over the LAN.
set -e
cd "$(dirname "$0")"
TARGET=${1:-h2dev}
[ $# -gt 0 ] && shift
REPO=$(cd ../.. && pwd)
T=""
TA=$(DRIVE_USER=drive-apitest sh mksession.sh "$TARGET")
TB=$(DRIVE_USER=drive-apitest2 sh mksession.sh "$TARGET")
[ -n "$TA" ] && [ -n "$TB" ] || { echo "no session"; exit 1; }
cleanup() {
    sh mksession.sh "$TARGET" del "$TA" || true
    sh mksession.sh "$TARGET" del "$TB" || true
    [ -n "$T" ] && kill "$T" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
if [ "$TARGET" = h2dev ]; then
    . "$REPO/bin/_common.sh"
    PORT=${DRIVE_PORT:-19445}
    # shellcheck disable=SC2086
    ssh $VM_SSH_OPTS -o ExitOnForwardFailure=yes -N -L "$PORT:localhost:443" "$VM_TARGET" & T=$!
    sleep 3
    BASE=https://localhost:$PORT
else
    BASE=https://${PI_HOST:-192.168.25.194}
fi
python3 test_api.py "$BASE" "$TA" "$TB" --remote "$TARGET" "$@"
