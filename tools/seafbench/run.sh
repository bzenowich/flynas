#!/bin/sh
# Seafile stress test on the Pi, from the Linux host (dfly/).
#   sh tools/seafbench/run.sh OUTDIR [seafload args...]
# Needs: a FlyNAS Seafile VM answering at $SEAFILE_URL, $CHROME and the
# FlyNAS admin TOTP (tools/pisd/flynas-admin.totp) for the SSO session.
# Pi side: pimon (5 s CSV: CPU, memory, genet0, SoC temp, disk rd/wr per
# disk), QEMU %CPU/RSS, hammer2 counters and df before/after.
set -eu
OUT=$1; shift
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
PI=${PI:-192.168.25.194}
SEAFILE_URL=${SEAFILE_URL:-http://$PI:20001/}
O="-F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts"
pi() { ssh $O root@$PI sh; }

[ -f "$OUT/cookies.json" ] || (cd tools/uitest && FLYNAS_URL=https://$PI \
    TOTP_SECRET=$(cat ../pisd/flynas-admin.totp) SEAFILE_URL=$SEAFILE_URL \
    OUT="$OUT/cookies.json" node seafile-session.mjs) | tee "$OUT/sso.log"
[ -f "$OUT/cookies.json" ] || { echo "no Seafile session (see $OUT/sso.log)"; exit 1; }

scp -q $O tools/seafbench/pimon root@$PI:/root/seafbench-pimon
scp -q $O tools/seafbench/pi-collect.sh root@$PI:/root/seafbench-collect.sh
echo "sh /root/seafbench-collect.sh start ${VM:-seafpi}" | pi
sleep 10   # a baseline sample or two before the load
python3 tools/seafbench/seafload.py "$SEAFILE_URL" "$OUT/cookies.json" --out "$OUT" "$@" | tee "$OUT/load.log"
sleep 10
echo "sh /root/seafbench-collect.sh stop" | pi
scp -q $O "root@$PI:/root/seafbench/*" "$OUT/"
echo "results in $OUT"
