#!/bin/sh
# bench.sh LABEL TOKEN [tus.py load options] — one Drive load run against
# the Pi from the host: tus.py load (uploads + light-request probes) while
# lsprof.sh (tools/langstudy, copied to the Pi's /root/drive) samples nginx
# CPU and kern.cp_time over the middle of the run. Take the Pi lock first.
# SCHEME=http needs a temporary plain-http Drive location (measurement only).
# DD=MB adds a concurrent uncompressible dd of that size to /data/r6pi.
# Output: $RES/LABEL.txt (+ .json)
cd "$(dirname "$0")/../.."
L=$1; TOK=$2; shift 2
RES=${RES:-/tmp/claude-1000/-home-bz-code-flynas/d9e0ebb2-9b16-4c12-9275-a6eb2e0b3ac0/scratchpad/drive/res}
SECS=${SECS:-60}
mkdir -p "$RES"
PI() { ssh -F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 \
    -o UserKnownHostsFile=tools/pisd/known_hosts root@${PI_HOST:-192.168.25.194} "$@"; }
P=$((SECS - 15))
echo "(sleep 10; sh /root/drive/lsprof.sh $P nginx > /root/drive/prof-$L.txt 2>&1) > /dev/null 2>&1 < /dev/null &" | PI sh
if [ -n "$DD" ]; then
    echo "(sleep 3; dd if=/dev/urandom of=/data/r6pi/drive/dd.tmp bs=1m count=$DD > /root/drive/dd-$L.txt 2>&1; rm -f /data/r6pi/drive/dd.tmp) > /dev/null 2>&1 < /dev/null &" | PI sh
fi
python3 tools/drive/tus.py load ${SCHEME:-https}://${PI_HOST:-192.168.25.194} "$TOK" --label "$L" \
    --secs "$SECS" --json "$RES/$L.json" "$@" > "$RES/$L.txt" 2>&1
sleep 6
PI "cat /root/drive/prof-$L.txt; [ -f /root/drive/dd-$L.txt ] && tail -1 /root/drive/dd-$L.txt; df -m /data/r6pi | tail -1" >> "$RES/$L.txt"
cat "$RES/$L.txt"
