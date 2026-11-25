#!/bin/sh
# P7 soak, inside the guest as root (soak.sh copies it to /tmp):
#   soak-guest.sh run     write/verify loop on the last virtio disk, forever
#   soak-guest.sh status  "last-iter oks mismatches dmesg-errors"
case $1 in
run)
	d=$(ls /dev/vd? | tail -1); i=0
	# After a kill -9 of QEMU: the last fsynced, verified region must have
	# survived. Regions are distinct (offset cycles mod 7), so a write cut
	# off mid-way never touches the one recorded in soak.last.
	if [ -s /root/soak.last ]; then
		read li loff lh < /root/soak.last
		if [ -n "$lh" ]; then
			r=$(dd if=$d bs=1M skip=$loff count=128 2>/dev/null | sha256sum | cut -c1-64)
			if [ "$lh" = "$r" ]; then echo "resume-check $li ok"; else echo "resume-check $li MISMATCH $lh $r"; fi
		fi
	fi
	while :; do
		i=$((i+1)); off=$(( (i % 7) * 128 ))
		dd if=/dev/urandom of=/tmp/w bs=1M count=128 2>/dev/null
		h=$(sha256sum /tmp/w | cut -c1-64)
		dd if=/tmp/w of=$d bs=1M seek=$off conv=fsync 2>/dev/null
		echo 3 > /proc/sys/vm/drop_caches
		r=$(dd if=$d bs=1M skip=$off count=128 2>/dev/null | sha256sum | cut -c1-64)
		if [ "$h" = "$r" ]; then
			echo "$i ok"; echo "$i $off $h" > /root/soak.last; sync
		else
			echo "$i MISMATCH $h $r"
		fi
		gzip -1 -c /tmp/w > /dev/null
	done ;;
status)
	echo "$(tail -n 1 /root/soak.log | cut -d' ' -f1) $(grep -c ok /root/soak.log) $(grep -c MISMATCH /root/soak.log) $(dmesg | grep -ciE 'oops|bug:|call trace|i/o error|ext4-fs error')" ;;
esac
