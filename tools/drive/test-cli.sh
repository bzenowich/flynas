#!/bin/sh
# test-cli.sh [h2dev|pi] [test_cli.py options] — flydrive.py end to end
# (test_cli.py) as the throwaway user drive-apitest (created on first
# use, session deleted afterwards). h2dev goes through an
# ssh tunnel (port 19446); the Pi is reached directly over the LAN.
set -e
cd "$(dirname "$0")"
TARGET=${1:-h2dev}
[ $# -gt 0 ] && shift
REPO=$(cd ../.. && pwd)
T=""
TA=$(DRIVE_USER=drive-apitest sh mksession.sh "$TARGET")
[ -n "$TA" ] || { echo "no session"; exit 1; }
cleanup() {
    sh mksession.sh "$TARGET" del "$TA" || true
    [ -n "$T" ] && kill "$T" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
if [ "$TARGET" = h2dev ]; then
    . "$REPO/bin/_common.sh"
    PORT=${DRIVE_PORT:-19446}
    # shellcheck disable=SC2086
    ssh $VM_SSH_OPTS -o ExitOnForwardFailure=yes -N -L "$PORT:localhost:443" "$VM_TARGET" & T=$!
    sleep 3
    BASE=https://localhost:$PORT
else
    BASE=https://${PI_HOST:-192.168.25.194}
fi
python3 test_cli.py "$BASE" "$TA" "$@"
