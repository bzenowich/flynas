#!/bin/sh
# Encrypted-storage unlock UI test (test-unlock.mjs).
#
# Stateful, like the storage test, so not part of run-all.sh: it
# DESTROYS the scratch disks vbd1-4 (flcrypt format + HAMMER2 RAID6 on
# the mappings), points /etc/rc.conf.d/flcrypt at them, runs the test,
# then closes the array, removes that rc.conf.d file and restarts flynas
# (the test leaves the admin rate-limited, and only a restart clears the
# shared dict).  Needs /usr/local/sbin/flcrypt (bin/deploy builds it) and
# rc.d/flcrypt on the guest; this copies the rc script over.
set -e
cd "$(dirname "$0")"
REPO="$(cd ../.. && pwd)"
. "$REPO/bin/_common.sh"

DB="/usr/local/flynas/flynas.db"
PORT="${FLYNAS_PORT:-19443}"
UNLOCK_PASS="uitest unlock passphrase"
export FLYNAS_PORT="$PORT" UNLOCK_PASS

T=""
cleanup() {
    [ -n "$T" ] && kill "$T" 2>/dev/null || true
    vssh sh <<'EOF' || true
service flcrypt onestop >/dev/null 2>&1
/usr/local/sbin/flcrypt close -a >/dev/null 2>&1
rm -f /etc/rc.conf.d/flcrypt /var/tmp/uitest-unlock.pw
service flynas restart >/dev/null 2>&1
EOF
}
trap cleanup EXIT INT TERM

vssh 'sh -c "cat > /usr/local/etc/rc.d/flcrypt && chmod 755 /usr/local/etc/rc.d/flcrypt"' \
    < "$REPO/overlay/usr/local/etc/rc.d/flcrypt"

echo "== building a locked flcrypt array on vbd1-4"
vssh sh <<EOF
set -e
F=/usr/local/sbin/flcrypt; DEVS="/dev/vbd1 /dev/vbd2 /dev/vbd3 /dev/vbd4"
P=/var/tmp/uitest-unlock.pw
for d in \$DEVS; do mount | grep -q "^\$d" && { echo "\$d is mounted"; exit 1; }; done
umask 077; printf '%s\n' "$UNLOCK_PASS" > \$P
kldstat -q -m hammer2 || kldload hammer2
\$F close -a >/dev/null 2>&1 || true
\$F format -f -t 200 -c aes-xts-plain64 -s 512 -L FLC -P \$P \$DEVS >/dev/null 2>&1
\$F open -P \$P \$DEVS >/dev/null
newfs_hammer2 -R 6 -L FLC /dev/mapper/h2c0 /dev/mapper/h2c1 /dev/mapper/h2c2 /dev/mapper/h2c3 >/dev/null
\$F close -a >/dev/null
mkdir -p /etc/rc.conf.d /data/flc
printf 'flcrypt_devices="%s"\nflcrypt_mount="FLC /data/flc"\n' "\$DEVS" > /etc/rc.conf.d/flcrypt
service flynas restart >/dev/null
EOF

TOTP_SECRET=$(vssh sh <<EOF
sqlite3 $DB "SELECT totp_secret FROM users WHERE is_admin=1 LIMIT 1"
EOF
)
[ -n "$TOTP_SECRET" ] || { echo "no admin TOTP secret found"; exit 1; }
export TOTP_SECRET

# shellcheck disable=SC2086  # VM_SSH_OPTS must word-split
ssh $VM_SSH_OPTS -o ExitOnForwardFailure=yes -N -L "$PORT:localhost:443" \
    "$VM_TARGET" & T=$!
sleep 3
curl -ks "https://localhost:$PORT/api/health" >/dev/null \
    || { echo "tunnel/health check failed"; exit 1; }
mkdir -p /tmp/flynas-uitest

echo "== test-unlock.mjs"
node test-unlock.mjs
echo "== syslog"
vssh sh <<'EOF'
grep 'storage unlock' /var/log/messages | tail -8
EOF
