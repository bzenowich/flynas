#!/bin/sh
# test_dm.sh FLCRYPT RCSCRIPT DEV0 DEV1 DEV2 DEV3 — flcrypt with real
# dm-crypt mappings and a HAMMER2 RAID6 array on top (DragonFly).
# DESTROYS the four devices.  Needs the dm_target_crypt with sector_size
# and Adiantum (dmcrypt_mp.patch).
F=${1:?usage: test_dm.sh FLCRYPT RCSCRIPT DEV0 DEV1 DEV2 DEV3}; RC=$2; shift 2
[ $# = 4 ] || { echo "four devices"; exit 1; }
DEVS="$*"; D=/var/tmp/flctest; M=/mnt/flc; T=/mnt/flcsrc
pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  PASS: $*"; }
bad()  { fail=$((fail+1)); echo "  FAIL: $*"; }
expect() { want=$1; shift; what=$1; shift
  "$@" > $D/out 2>&1; got=$?
  if [ "$got" = "$want" ]; then ok "$what"; else bad "$what (exit $got, want $want)"; sed 's/^/      /' $D/out; fi; }
nmaps() { ls /dev/mapper 2>/dev/null | grep -c '^h2c[0-9]'; }
spec() { echo /dev/mapper/h2c0:/dev/mapper/h2c1:/dev/mapper/h2c2:/dev/mapper/h2c3@FLC; }
now() { date +%s; }
mkdir -p $D $M $T
mount | grep -q " $T " || mount_tmpfs -o size=300m tmpfs $T
[ -s $T/src ] || dd if=/dev/urandom of=$T/src bs=1m count=256 2>/dev/null
SUM=$(md5 -q $T/src)
printf 'pi test passphrase 1\n' > $D/pw
printf 'not the passphrase\n' > $D/pw.bad
head -c 64 /dev/urandom > $D/kf
umount $M 2>/dev/null; $F close -a > /dev/null 2>&1
kldunload dm_target_crypt 2>/dev/null

echo "== format and open"
t0=$(now); $F format -f -v -r -L FLC -P $D/pw $DEVS > $D/fmt 2>&1; rc=$?; t1=$(now)
[ $rc = 0 ] && ok "format ($((t1-t0)) s, $(grep -o '[0-9]* iterations' $D/fmt))" || { bad "format"; cat $D/fmt; }
RK=$(awk '/Recovery key/{getline; getline; print $1}' $D/fmt); echo "$RK" > $D/rk
t0=$(now); expect 0 "open with the passphrase (dm_target_crypt autoloaded)" $F open -P $D/pw $DEVS; t1=$(now)
echo "      open of 4 members took $((t1-t0)) s"
[ $(nmaps) = 4 ] && ok "4 mappings" || bad "$(nmaps) mappings"
kldstat | grep -q dm_target_crypt && ok "module loaded" || bad "module not loaded"
dmsetup table h2c0 > $D/tbl
grep -q 'xchacha12,aes-adiantum-plain64 0* 0 /dev/.* 2048 1 sector_size:4096' $D/tbl && ok "table: cipher, zeroed key, offset 2048, sector_size:4096" || { bad "table"; cat $D/tbl; }
expect 1 "open again refused (mappings exist)" $F open -P $D/pw $DEVS

echo "== data lands encrypted in the data area"
yes AAAAAAAAAAAAAAA | head -c 1048576 > $D/pat
dd if=$D/pat of=/dev/mapper/h2c0 bs=64k 2>/dev/null
dd if=/dev/mapper/h2c0 of=$D/back bs=64k count=16 2>/dev/null
cmp -s $D/pat $D/back && ok "reads back through the mapping" || bad "readback differs"
D0=$(echo $DEVS | awk '{print $1}')
dd if=$D0 of=$D/raw bs=64k skip=16 count=16 2>/dev/null
grep -q AAAAAAAA $D/raw && bad "plaintext on the slice" || ok "no plaintext at the data offset"
cmp -s $D/raw $D/pat && bad "raw equals pattern" || true
$F dump $D0 2>&1 | grep -q 'primary ok.*backup ok' && ok "headers intact after writing the data area" || bad "header damaged"

echo "== HAMMER2 RAID6 on top"
newfs_hammer2 -R 6 -L FLC /dev/mapper/h2c0 /dev/mapper/h2c1 /dev/mapper/h2c2 /dev/mapper/h2c3 > $D/newfs 2>&1 && ok "newfs_hammer2 -R 6" || { bad "newfs"; tail $D/newfs; }
mount -t hammer2 $(spec) $M && ok "mount" || bad "mount"
t0=$(now); dd if=$T/src of=$M/f bs=1m 2>/dev/null; sync; t1=$(now)
echo "      256 MB written in $((t1-t0)) s"
expect 1 "format refused on a mapped member" $F format -f -t 100 -P $D/pw $D0
expect 1 "close refused while mounted" $F close h2c1
[ $(nmaps) = 4 ] && ok "mapping kept" || bad "mapping removed under a mount"
umount $M
expect 0 "close -a" $F close -a
[ $(nmaps) = 0 ] && ok "no mappings left" || bad "$(nmaps) left"
expect 0 "open with the recovery key" $F open -P $D/rk $DEVS
mount -t hammer2 $(spec) $M
[ "$(md5 -q $M/f)" = "$SUM" ] && ok "data intact after close/open (cold read)" || bad "md5 differs"
umount $M; $F close -a > /dev/null

echo "== degraded and failed unlocks"
expect 2 "wrong passphrase: exit 2" $F open -P $D/pw.bad $DEVS
[ $(nmaps) = 0 ] && ok "nothing mapped" || bad "$(nmaps) mapped"
D3=$(echo $DEVS | awk '{print $1, $2, $3}'); D3B=$(echo $DEVS | awk '{print $4}')
expect 0 "open three members" $F open -P $D/pw $D3
mount -t hammer2 /dev/mapper/h2c0:/dev/mapper/h2c1:/dev/mapper/h2c2@FLC $M 2>$D/mnt && ok "mount degraded (3 of 4)" || { bad "degraded mount"; cat $D/mnt; }
[ "$(md5 -q $M/f 2>/dev/null)" = "$SUM" ] && ok "degraded read intact" || bad "degraded md5"
# member 3 "replaced": a new header on its slice (join), then resilver
expect 0 "join a replacement as member 3 (-f over the old header)" $F join -f -t 200 -m $D0 -i 3 -P $D/pw $D3B
expect 0 "open the new member" $F open -P $D/pw $D3B
# as in group G5: remount with all four; the member left out of the degraded
# mount is FAILED (and the new one has no HAMMER2 header), then resilver it
umount $M; mount -t hammer2 $(spec) $M 2>$D/mnt && ok "mount all four, member 3 FAILED" || { bad "remount"; cat $D/mnt; }
hammer2 -s $M raid replace /dev/mapper/h2c3 /dev/mapper/h2c3 > $D/repl 2>&1 && ok "raid replace (resilver) onto the new mapping" || { bad "raid replace"; cat $D/repl; }
umount $M 2>/dev/null; $F close -a > /dev/null
expect 0 "all four open after the replace" $F open -P $D/pw $DEVS
# parity of every allocated stripe, member 3 included, checked offline
H2C=$(command -v h2stripe_check || find /root /usr/local/bin /var/tmp -name h2stripe_check -type f 2>/dev/null | head -1); H2C=${H2C:-h2stripe_check}
if [ -x $H2C ]; then
  expect 0 "h2stripe_check: parity consistent on all four" $H2C /dev/mapper/h2c0 /dev/mapper/h2c1 /dev/mapper/h2c2 /dev/mapper/h2c3
else echo "      (no $H2C: parity check skipped)"; fi
# without member 0, reads need member 3's columns (2 of 4 must hold data)
mount -t hammer2 /dev/mapper/h2c1:/dev/mapper/h2c2:/dev/mapper/h2c3@FLC $M 2>$D/mnt && ok "mount with members 1, 2, 3" || { bad "mount 1+2+3"; cat $D/mnt; }
[ "$(md5 -q $M/f 2>/dev/null)" = "$SUM" ] && ok "data read with the rebuilt member intact" || bad "md5 after resilver"
umount $M 2>/dev/null; $F close -a > /dev/null
rm -f $D/m3.hdr; $F backup $D3B $D/m3.hdr > /dev/null
dd if=/dev/zero of=$D3B bs=4096 count=1 2>/dev/null
expect 0 "primary of member 3 zeroed: still opens from the backup" $F open -n -P $D/pw $DEVS
$F repair $D3B > /dev/null 2>&1
expect 0 "addkey a keyfile" $F addkey -t 200 -P $D/pw -K $D/kf $DEVS

echo "== rc.d script"
mkdir -p /usr/local/etc/rc.d; cp $RC /usr/local/etc/rc.d/flcrypt; chmod 755 /usr/local/etc/rc.d/flcrypt
env flcrypt_devices="$DEVS" flcrypt_mount="FLC $M" sh /usr/local/etc/rc.d/flcrypt onestart < /dev/null > $D/rc 2>&1
grep -q 'stays locked' $D/rc && [ $(nmaps) = 0 ] && ok "no keyfile, no console: stays locked" || { bad "locked case"; cat $D/rc; }
env flcrypt_devices="$DEVS" flcrypt_keyfile=$D/kf flcrypt_mount="FLC $M" sh /usr/local/etc/rc.d/flcrypt onestart < /dev/null > $D/rc 2>&1
mount | grep -q " on $M (hammer2" && ok "keyfile: opened and mounted" || { bad "keyfile start"; cat $D/rc; }
[ "$(md5 -q $M/f 2>/dev/null)" = "$SUM" ] && ok "data intact via rc.d" || bad "rc.d md5"
env flcrypt_devices="$DEVS" flcrypt_mount="FLC $M" sh /usr/local/etc/rc.d/flcrypt onestop > $D/rc 2>&1
! mount | grep -q " on $M " && [ $(nmaps) = 0 ] && ok "stop: unmounted and closed" || { bad "stop"; cat $D/rc; }

echo "=== $pass PASS, $fail FAIL ==="
umount $T 2>/dev/null
[ $fail = 0 ]
