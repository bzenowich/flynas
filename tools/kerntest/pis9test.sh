#!/bin/sh
# Delete (UNMAP) test on the Pi's scratch slices da0s9 and da2s9 only:
# integrity of neighbours, deletes racing writes on both disks at once,
# UAS resets, and da0s9 write throughput before and after a full delete.
# Run from /root/kerntest; prints "PIS9 PASS" or "PIS9 FAIL".
cd "$(dirname "$0")"
fail=0
A=/dev/da0s9 B=/dev/da2s9
dmesg | grep -E 'supports (UNMAP|TRIM)'
sysctl kern.cam.da | grep -E '\.[0-3]\.(delete_method|unmap_max|lbp_flags)'
r0=$(sysctl -n dev.uas.0.resets dev.uas.1.resets dev.uas.2.resets dev.uas.3.resets | tr '\n' ' ')
echo "uas resets before: $r0"
c0=$(sysctl -n kern.cam.da.0.delete_cmds)
for d in $A $B; do
	echo "== integrity $d"
	./blkpat w $d 0 256m 7 || fail=1
	./dtrim $d 64m 64m || fail=1
	./blkpat v $d 0 64m 7 || fail=1
	./blkpat v $d 128m 128m 7 || fail=1
	./blkpat z $d 64m 64m
	# 4K-granular edges: delete one block between two kept ones
	./dtrim $d 200m 4k || fail=1
	./blkpat v $d 196m 4k 7 || fail=1
	./blkpat v $d 204m 4k 7 || fail=1
done
echo "== deletes racing writes on both disks"
./blkpat w $A 512m 512m 9 & p1=$!
./blkpat w $B 512m 512m 9 & p2=$!
i=0
while [ $i -lt 30 ]; do
	./dtrim $A 256m 128m > /dev/null || fail=1
	./dtrim $B 256m 128m > /dev/null || fail=1
	./dtrim $A 1100m 1m > /dev/null || fail=1
	i=$((i + 1))
done
wait $p1 || fail=1
wait $p2 || fail=1
./blkpat v $A 512m 512m 9 || fail=1
./blkpat v $B 512m 512m 9 || fail=1
./blkpat v $A 0 64m 7 || fail=1
echo "== throughput on $A (16 GB slice)"
./blkpat w $A 0 2g 1 | sed 's/^/fresh-ish: /'
./blkpat w $A 0 16g 2 | sed 's/^/fill all: /'
./blkpat w $A 0 2g 3 | sed 's/^/rewrite full: /'
./blkpat w $A 0 16g 4 | sed 's/^/refill all: /'
./blkpat w $A 0 2g 5 | sed 's/^/rewrite full: /'
./dtrim $A 0 16g || fail=1
./blkpat w $A 0 2g 6 | sed 's/^/after delete: /'
./blkpat v $A 0 2g 6 > /dev/null || fail=1
r1=$(sysctl -n dev.uas.0.resets dev.uas.1.resets dev.uas.2.resets dev.uas.3.resets | tr '\n' ' ')
echo "uas resets after: $r1"
[ "$r0" = "$r1" ] || fail=1
sysctl kern.cam.da.0.delete_cmds kern.cam.da.0.delete_blocks \
    kern.cam.da.0.delete_errors kern.cam.da.2.delete_cmds \
    kern.cam.da.2.delete_blocks kern.cam.da.2.delete_errors
echo "da0 delete commands this run: $(($(sysctl -n kern.cam.da.0.delete_cmds) - c0))"
[ "$(sysctl -n kern.cam.da.0.delete_errors)" = 0 ] || fail=1
[ "$(sysctl -n kern.cam.da.2.delete_errors)" = 0 ] || fail=1
[ $fail = 0 ] && echo "PIS9 PA""SS" || echo "PIS9 FA""IL"
