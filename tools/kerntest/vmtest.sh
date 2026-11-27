#!/bin/sh
# Runs inside the virt guest (see run-vm.sh): deletes on every da disk
# with a delete method, neighbour integrity, deletes racing writes, and
# the kqueue udata test.  Prints "VMTEST PASS" or "VMTEST FAIL".
cd "$(dirname "$0")"
# QEMU usb-storage/uas hang on 1 MB transfers on any kernel (seen on
# the 2026-11-24 kernel too); the VM run sets BLKPAT_CHUNK=64k.
fail=0
n=0
# progress, so that a hang shows where it is
( while :; do sleep 20; date; ps -axo pid,stat,wchan,command | grep -E '[b]lkpat|[d]trim'
  sysctl kern.cam.da | grep -E 'delete_(cmds|errors)'; done ) & wd=$!
set -x
sysctl kern.cam.da | grep -E 'delete_method|unmap_max|lbp_flags|trim_enabled'
for d in $(sysctl kern.cam.da | awk -F. '/\.delete_method:/ { print $4 }' | sort -n); do
	m=$(sysctl -n kern.cam.da.$d.delete_method)
	echo "== da$d $m"
	case $m in UNMAP|ATA_TRIM) ;; *) continue ;; esac
	dev=/dev/da$d
	n=$((n + 1))
	./blkpat w $dev 0 32m 7 || fail=1
	./dtrim $dev 8m 8m || fail=1
	./blkpat v $dev 0 8m 7 || fail=1
	./blkpat v $dev 16m 16m 7 || fail=1
	./blkpat z $dev 8m 8m
	# deletes of 0-8m racing pattern writes to 16-32m
	./blkpat w $dev 16m 16m 9 & p=$!
	i=0
	while [ $i -lt 20 ]; do
		./dtrim $dev 0 8m > /dev/null || fail=1
		i=$((i + 1))
	done
	wait $p || fail=1
	./blkpat v $dev 16m 16m 9 || fail=1
	./blkpat v $dev 8m 0 9 > /dev/null
	# bad ranges must fail cleanly
	./dtrim $dev 1 512 > /dev/null 2>&1 && { echo "unaligned accepted"; fail=1; }
	./dtrim $dev 0 1g > /dev/null 2>&1 && { echo "past end accepted"; fail=1; }
	sysctl kern.cam.da.$d.delete_cmds kern.cam.da.$d.delete_blocks \
	    kern.cam.da.$d.delete_errors
	[ "$(sysctl -n kern.cam.da.$d.delete_errors)" = 0 ] || fail=1
done
[ $n -ge ${MIN_DISKS:-1} ] || { echo "only $n delete-capable disks"; fail=1; }
./kqudata || fail=1
kill $wd
set +x
[ $fail = 0 ] && echo "VMTEST PA""SS" || echo "VMTEST FA""IL"
