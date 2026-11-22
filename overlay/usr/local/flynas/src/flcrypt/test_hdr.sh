#!/bin/sh
# test_hdr.sh FLCRYPT [DIR] — header and key-slot tests on plain files.
# No device-mapper needed (open -n only checks keys); runs on the Linux
# host (FLC_NO_DM build) and on DragonFly.  The tamper tests need python3
# and are skipped without it.
F=${1:?usage: test_hdr.sh FLCRYPT [DIR]}
D=${2:-$(mktemp -d)}; mkdir -p "$D"
pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  PASS: $*"; }
bad()  { fail=$((fail+1)); echo "  FAIL: $*"; }
expect() { # expect CODE description command...
  want=$1; shift; what=$1; shift
  "$@" > $D/out 2>&1; got=$?
  if [ "$got" = "$want" ]; then ok "$what"; else bad "$what (exit $got, want $want)"; sed 's/^/      /' $D/out; fi
}
mk() { rm -f $D/m$1; dd if=/dev/zero of=$D/m$1 bs=1m seek=63 count=1 2>/dev/null || dd if=/dev/zero of=$D/m$1 bs=1M seek=63 count=1 2>/dev/null; }
for i in 0 1 2 3; do mk $i; done
M="$D/m0 $D/m1 $D/m2 $D/m3"
printf 'correct horse battery\n' > $D/pw
printf 'wrong horse battery\n' > $D/pw.bad
printf 'new staple passphrase\n' > $D/pw.new
head -c 64 /dev/urandom > $D/kf
head -c 64 /dev/urandom > $D/kf.bad
head -c 16 /dev/urandom > $D/kf.short

echo "== format"
$F format -t 100 -r -k $D/kf -L TEST -P $D/pw $M > $D/fmt 2>&1; rc=$?
[ $rc = 0 ] && ok "format 4 members" || { bad "format ($rc)"; cat $D/fmt; }
RK=$(awk '/Recovery key/{getline; getline; print $1}' $D/fmt)
echo "$RK" | grep -qE '^([A-Z2-7]{4}-){7}[A-Z2-7]{4}$' && ok "recovery key printed ($RK)" || bad "recovery key format: '$RK'"
expect 1 "format refuses an existing header" $F format -t 100 -P $D/pw $D/m0
$F dump $M > $D/dump 2>&1
[ $(grep -c 'primary ok (seq 1), backup ok (seq 1)' $D/dump) = 4 ] && ok "dump: both copies valid on all members" || { bad "dump"; cat $D/dump; }
grep -q 'member       2 of 4' $D/dump && ok "dump: member index" || bad "dump: member index"
grep -q 'xchacha12,aes-adiantum-plain64, 256-bit key, 4096-byte sectors' $D/dump && ok "dump: default cipher" || bad "dump: cipher"
grep -q 'offset 1048576, 65011712 bytes' $D/dump && ok "dump: data area 1 MB .. end - 1 MB" || { bad "dump: data area"; grep data $D/dump; }
[ $(grep -c 'slot [012] ' $D/dump) = 12 ] && ok "dump: 3 slots per member" || bad "dump: slots"
[ $(awk '/array/{print $2}' $D/dump | sort -u | wc -l) = 1 ] && ok "one array uuid" || bad "array uuids differ"

echo "== open -n"
expect 0 "passphrase opens all" $F open -n -P $D/pw $M
expect 2 "wrong passphrase opens none" $F open -n -P $D/pw.bad $M
echo "$RK" > $D/rk; expect 0 "recovery key opens all" $F open -n -P $D/rk $M
echo "$RK" | tr 'A-Z' 'a-z' | tr -d '-' > $D/rk2; expect 0 "recovery key, lower case without dashes" $F open -n -P $D/rk2 $M
expect 0 "keyfile opens all" $F open -n -k $D/kf $M
expect 2 "wrong keyfile opens none" $F open -n -k $D/kf.bad $M
expect 1 "short keyfile refused" $F open -n -k $D/kf.short $D/m0
expect 2 "keyfile bytes as passphrase do not open" sh -c "head -c 20 $D/kf | tr -d '\n' > $D/kfp; $F open -n -P $D/kfp $D/m0"

mk 4; $F format -t 100 -P $D/pw $D/m4 > /dev/null 2>&1
expect 1 "members of two arrays refused" $F open -n -P $D/pw $D/m0 $D/m4
cp $D/m1 $D/m1dup
expect 1 "the same member twice refused" $F open -n -P $D/pw $D/m1 $D/m1dup
rm -f $D/m1dup

echo "== passwd / addkey / delkey"
expect 0 "passwd (slot 0)" $F passwd -t 100 -P $D/pw -Q $D/pw.new $M
expect 2 "old passphrase no longer opens" $F open -n -P $D/pw $M
expect 0 "new passphrase opens" $F open -n -P $D/pw.new $M
expect 0 "recovery still opens after passwd" $F open -n -P $D/rk $M
expect 0 "addkey second passphrase" $F addkey -t 100 -P $D/pw.new -Q $D/pw -l admin2 $M
expect 0 "both passphrases open" sh -c "$F open -n -P $D/pw $M && $F open -n -P $D/pw.new $M"
$F dump $D/m1 | grep -q 'slot 3       passphrase.*admin2' && ok "slot 3 named admin2" || bad "addkey slot/name"
expect 1 "addkey to an occupied slot refused" $F addkey -t 100 -s 0 -P $D/pw -Q $D/pw.bad $D/m0
expect 1 "delkey of the slot that authorised refused" $F delkey -s 3 -P $D/pw $M
expect 0 "delkey slot 3 with another key" $F delkey -s 3 -P $D/pw.new $M
expect 2 "deleted passphrase no longer opens" $F open -n -P $D/pw $M
expect 0 "delkey keyfile slot" $F delkey -s 2 -P $D/pw.new $M
expect 2 "deleted keyfile no longer opens" $F open -n -k $D/kf $M
expect 0 "delkey recovery slot" $F delkey -s 1 -P $D/pw.new $M
expect 1 "delkey of the last slot refused" $F delkey -f -s 0 -P $D/pw.new $D/m0
# check-first: m3 has only slot 0; asking to delete slot 1 everywhere fails before m0..m2 change
$F addkey -t 100 -s 1 -P $D/pw.new -Q $D/pw $D/m0 $D/m1 $D/m2 > /dev/null 2>&1
s0=$(md5sum < $D/m0 2>/dev/null || md5 -q $D/m0)
expect 1 "delkey refused when one member lacks the slot" $F delkey -s 1 -P $D/pw.new $M
s1=$(md5sum < $D/m0 2>/dev/null || md5 -q $D/m0)
[ "$s0" = "$s1" ] && ok "no member changed by the refused delkey" || bad "m0 changed by a refused delkey"
expect 0 "addkey a keyfile" $F addkey -t 100 -P $D/pw.new -K $D/kf $M
expect 0 "keyfile opens again" $F open -n -k $D/kf $M

echo "== join (replacement member)"
mk 5; mk 6
expect 1 "join with a member's own index refused" $F join -t 100 -m $D/m0 -i 0 -P $D/pw.new $D/m5
expect 2 "join with a wrong passphrase refused" $F join -t 100 -m $D/m0 -i 2 -P $D/pw.bad $D/m5
expect 2 "join with a recovery key of another array refused" sh -c "echo AAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAA > $D/rkx; $F join -t 100 -m $D/m0 -i 2 -P $D/pw.new -R $D/rkx $D/m5"
expect 0 "join as member 2 with passphrase and keyfile" $F join -t 100 -m $D/m0 -i 2 -P $D/pw.new -k $D/kf $D/m5
expect 0 "joined member opens with members 0, 1, 3" $F open -n -P $D/pw.new $D/m0 $D/m1 $D/m5 $D/m3
expect 0 "joined member opens with the keyfile" $F open -n -k $D/kf $D/m5
expect 1 "joined member and old member 2 together refused (both index 2)" $F open -n -P $D/pw.new $D/m2 $D/m5
expect 1 "join onto a disk with a header refused" $F join -t 100 -m $D/m0 -i 2 -P $D/pw.new $D/m5
$F dump $D/m5 | grep -q 'member       2 of 4' && ok "joined header: index 2 of 4" || bad "joined index"

echo "== header copies"
$F dump $D/m1 > $D/d1; seq=$(awk '/headers/{print $4}' $D/d1 | tr -d '(),')
dd if=/dev/urandom of=$D/m1 bs=4096 count=1 conv=notrunc 2>/dev/null
expect 0 "primary destroyed: opens from the backup" $F open -n -P $D/pw.new $D/m1
$F dump $D/m1 2>&1 | grep -q 'primary BAD' && ok "dump shows primary BAD" || bad "dump after primary damage"
expect 0 "repair" $F repair $D/m1
$F dump $D/m1 2>&1 | grep -q 'primary ok.*backup ok' && ok "both copies valid after repair" || bad "repair"
sz=$(wc -c < $D/m2)
dd if=/dev/urandom of=$D/m2 bs=4096 seek=$((sz/4096 - 1)) count=1 conv=notrunc 2>/dev/null
expect 0 "backup destroyed: opens from the primary" $F open -n -P $D/pw.new $D/m2
$F repair $D/m2 > /dev/null 2>&1
dd if=/dev/urandom of=$D/m2 bs=4096 count=1 conv=notrunc 2>/dev/null
dd if=/dev/urandom of=$D/m2 bs=4096 seek=$((sz/4096 - 1)) count=1 conv=notrunc 2>/dev/null
expect 1 "both copies destroyed: no header" $F open -n -P $D/pw.new $D/m2

echo "== backup / restore"
expect 0 "backup m3" $F backup $D/m3 $D/m3.hdr
expect 1 "backup refuses to overwrite a file" $F backup $D/m3 $D/m3.hdr
expect 0 "restore onto a member with no valid header (m2)" $F restore $D/m2 $D/m3.hdr
expect 1 "restore of m3's header onto m0 refused" $F restore $D/m0 $D/m3.hdr
$F restore $D/m3 $D/m3.hdr > /dev/null 2>&1
expect 0 "restored header opens" $F open -n -P $D/pw.new $D/m3
# stale backup: rewrite only the primary of m0 by hand (old copy at the end)
cp $D/m0 $D/m0.save
$F passwd -t 100 -P $D/pw.new -Q $D/pw $D/m0 > /dev/null 2>&1
dd if=$D/m0.save of=$D/m0 bs=4096 count=1 conv=notrunc 2>/dev/null   # primary back to old seq
$F dump $D/m0 > $D/d0 2>&1
grep -q 'primary header is stale' $D/d0 && ok "older copy reported stale" || { bad "stale copy not reported"; cat $D/d0; }
expect 0 "newest copy wins (new passphrase)" $F open -n -P $D/pw $D/m0
expect 2 "... old passphrase does not open" $F open -n -P $D/pw.new $D/m0

if command -v python3 > /dev/null; then
  echo "== tampering"
  tamper() { # file offset bytes-hex: overwrite in the primary and the backup, fix the checksums
    python3 - "$@" <<'PY'
import sys, hashlib, os
f, off, data = sys.argv[1], int(sys.argv[2]), bytes.fromhex(sys.argv[3])
sz = os.path.getsize(f); bo = (sz & ~4095) - 4096
with open(f, 'r+b') as fp:
    for base in (0, bo):
        fp.seek(base); h = bytearray(fp.read(4096))
        h[off:off+len(data)] = data
        h[4064:4096] = hashlib.sha256(bytes(h[:4064])).digest()
        fp.seek(base); fp.write(h)
PY
  }
  cp $D/m1 $D/t1; tamper $D/t1 164 00020000      # sector_size 4096 -> 512
  expect 2 "sector size changed (checksum fixed): no slot opens" $F open -n -P $D/pw.new $D/t1
  cp $D/m1 $D/t1; tamper $D/t1 184 0000a00300000000   # data_size
  expect 2 "data size changed: no slot opens" $F open -n -P $D/pw.new $D/t1
  cp $D/m1 $D/t1; tamper $D/t1 96 $(printf 'aes-xts-plain64\0' | od -An -tx1 | tr -d ' \n')
  expect 2 "cipher changed: no slot opens" $F open -n -P $D/pw.new $D/t1
  cp $D/m1 $D/t1; python3 - $D/m2 $D/t1 <<'PY'
import sys, hashlib, os
src, dst = sys.argv[1], sys.argv[2]
def rd(f):
    with open(f,'rb') as fp: return bytearray(fp.read(4096))
a, b = rd(src), rd(dst)
b[256:256+160] = a[256:256+160]          # m2's slot 0 into m1's slot 0
b[4064:4096] = hashlib.sha256(bytes(b[:4064])).digest()
sz = os.path.getsize(dst); bo = (sz & ~4095) - 4096
with open(dst,'r+b') as fp:
    for base in (0, bo): fp.seek(base); fp.write(b)
PY
  expect 2 "slot copied from another member: does not open" $F open -n -P $D/pw.new $D/t1
  cp $D/m1 $D/t1; python3 - $D/t1 <<'PY'
import sys
f = sys.argv[1]
with open(f,'r+b') as fp:
    fp.seek(300); b = fp.read(1); fp.seek(300); fp.write(bytes([b[0]^1]))
PY
  $F dump $D/t1 2>&1 | grep -q 'primary BAD' && ok "one flipped bit fails the checksum" || bad "bit flip not detected"
else
  echo "  (no python3: tamper tests skipped)"
fi
echo "=== $pass PASS, $fail FAIL ==="
[ -z "$2" ] && rm -rf $D
[ $fail = 0 ]
