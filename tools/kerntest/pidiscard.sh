#!/bin/sh
# pidiscard.sh: hammer2 RAID6 discard (vfs.hammer2.discard) on a scratch
# 4-way array built on the s9 slices of da0-da3.  The s9 slices are
# scratch; s1 (live array), s2 and da3s5 are never touched.
#
# Builds the array, writes a keep file and 3 GB of churn files, deletes
# the churn, runs two bulkfree passes (stage, then free + discard), and
# checks: rz_discard_rows/cmds grew, rz_discard_errors stayed 0, each
# member's delete_cmds grew, the keep file verifies after a remount, and
# a scrub is clean.  Then writes 2 GB more into the discarded space and
# verifies that too (rows given back to the allocator are usable).
# Needs blkpat in the same directory.  Prints PIDISCARD PASS or FAIL.
cd "$(dirname "$0")" || exit 1
BP=$PWD/blkpat
MNT=/mnt/dtest
DEVS="/dev/da0s9 /dev/da1s9 /dev/da2s9 /dev/da3s9"
SPEC=$(echo $DEVS | tr ' ' ':')@DTEST
fail=0
bad() { echo "FAIL: $*"; fail=1; }
cnt() { sysctl -n vfs.hammer2.$1; }
dcmds() { for d in 0 1 2 3; do printf "%s " $(sysctl -n kern.cam.da.$d.delete_cmds); done; }

mount | grep -q " $MNT " && umount $MNT
mkdir -p $MNT
sysctl -w vfs.hammer2.autoreclaim_pct=0 > /dev/null
sysctl -w vfs.hammer2.discard=0 > /dev/null
newfs_hammer2 -R 6 -L DTEST $DEVS > /var/tmp/dtest_newfs.txt 2>&1 ||
    { cat /var/tmp/dtest_newfs.txt; echo "PIDISCARD FAIL"; exit 1; }
mount -t hammer2 $SPEC $MNT || { echo "PIDISCARD FAIL (mount)"; exit 1; }

touch $MNT/keep && $BP w $MNT/keep 0 268435456 7 || bad "keep write"
i=0
while [ $i -lt 6 ]; do
    touch $MNT/churn$i && $BP w $MNT/churn$i 0 536870912 $((100 + i)) > /dev/null || bad "churn$i write"
    i=$((i + 1))
done
sync
df -h $MNT
rm -f $MNT/churn*
sync

r0=$(cnt rz_discard_rows); c0=$(cnt rz_discard_cmds); e0=$(cnt rz_discard_errors)
d0=$(dcmds)
sysctl -w vfs.hammer2.discard=1 > /dev/null
t0=$(date +%s)
hammer2 bulkfree $MNT > /dev/null 2>&1 || bad "bulkfree 1"
r1=$(cnt rz_discard_rows)
hammer2 bulkfree $MNT > /dev/null 2>&1 || bad "bulkfree 2"
t1=$(date +%s)
sysctl -w vfs.hammer2.discard=0 > /dev/null
r2=$(cnt rz_discard_rows); c2=$(cnt rz_discard_cmds); e2=$(cnt rz_discard_errors)
d2=$(dcmds)
echo "rows: after pass1 +$((r1 - r0)), after pass2 +$((r2 - r0)); cmds +$((c2 - c0)); errors +$((e2 - e0)); skipped $(cnt rz_discard_skipped); $((t1 - t0)) s"
echo "delete_cmds before: $d0"
echo "delete_cmds after:  $d2"
dmesg | grep "v3 discard" | tail -3
[ $((r1 - r0)) -eq 0 ] || bad "pass 1 (staging only) discarded rows"
[ $((r2 - r0)) -gt 0 ] || bad "no rows discarded"
[ $((e2 - e0)) -eq 0 ] || bad "discard errors"
set -- $d0; b0=$1 b1=$2 b2=$3 b3=$4
set -- $d2
[ $1 -gt $b0 ] && [ $2 -gt $b1 ] && [ $3 -gt $b2 ] && [ $4 -gt $b3 ] ||
    bad "a member got no delete commands"
df -h $MNT

umount $MNT && mount -t hammer2 $SPEC $MNT || bad "remount"
$BP v $MNT/keep 0 268435456 7 || bad "keep verify after discard"
i=0
while [ $i -lt 4 ]; do
    touch $MNT/new$i && $BP w $MNT/new$i 0 536870912 $((200 + i)) > /dev/null || bad "new$i write"
    i=$((i + 1))
done
sync
umount $MNT && mount -t hammer2 $SPEC $MNT || bad "remount 2"
i=0
while [ $i -lt 4 ]; do
    $BP v $MNT/new$i 0 536870912 $((200 + i)) || bad "new$i verify"
    i=$((i + 1))
done
$BP v $MNT/keep 0 268435456 7 || bad "keep verify 2"
hammer2 -s $MNT raid scrub > /var/tmp/dtest_scrub.txt 2>&1; src=$?
sb=$(awk '$1 == "brefs_bad:" { print $2 }' /var/tmp/dtest_scrub.txt)
su=$(awk '$1 == "brefs_unrepairable:" { print $2 }' /var/tmp/dtest_scrub.txt)
sd=$(awk '$1 == "brefs_done:" { print $2 }' /var/tmp/dtest_scrub.txt)
echo "scrub: rc=$src done=$sd bad=$sb unrepairable=$su"
[ "$src" = 0 ] && [ "${sb:-x}" = 0 ] && [ "${su:-x}" = 0 ] && [ "${sd:-0}" -gt 0 ] || bad "scrub not clean"
umount $MNT
[ $fail -eq 0 ] && echo "PIDISCARD PASS" || echo "PIDISCARD FAIL"
