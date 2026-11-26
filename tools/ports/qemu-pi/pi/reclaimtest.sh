# on the Pi: sh reclaimtest.sh [SECS] -- random 4k overwrites of vblk0 from
# the guest (fio qd16) while sampling df, auto reclaim and vio errors.
# The test of hammer2-raid6 auto reclaim (vfs.hammer2.autoreclaim_pct).
T=${1:-600}
cd /vm/netbench; sh netvm.sh down >/dev/null 2>&1; sleep 1
mount | grep -q /mnt/r6 || mount -t hammer2 /dev/da0s1:/dev/da1s1:/dev/da2s1:/dev/da3s1@VBLK /mnt/r6 || exit 1
VBLK=/mnt/r6/vblk0.raw VNET=1 sh netvm.sh up nvmm >/dev/null 2>&1
K=/vm/qemu-pi/seed/id_guest; GO="-i $K -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
ssh -n $GO -p 2241 alpine@127.0.0.1 "doas apk add -q fio >/dev/null 2>&1; D=/dev/\$(for b in /sys/block/vd*; do [ \"\$(cat \$b/serial)\" = vblk0 ] && basename \$b; done)
doas fio --name=rw4k --filename=\$D --direct=1 --ioengine=libaio --rw=randwrite --bs=4k --iodepth=16 --runtime=$T --time_based --size=8G --output-format=terse --terse-version=3 2>&1 | awk -F';' '{ if (NF > 50) printf \"fio rw4k: %.1f MB/s %d iops\n\", \$48/1024, \$49; else print }'" > /tmp/reclaim.fio 2>&1 &
F=$!
i=0
while kill -0 $F 2>/dev/null; do
	sleep 15; i=$((i + 15))
	printf "%4ds %s runs=%s freed=%s err=%s\n" $i "$(df -m /mnt/r6 | awk 'NR==2 {print $3"M used "$5}')" \
	    "$(sysctl -n vfs.hammer2.autoreclaim_runs)" "$(sysctl -n vfs.hammer2.rz_bf_rows_freed)" \
	    "$(sysctl -n debug.nvmm_vio.blk_err 2>/dev/null)"
done
cat /tmp/reclaim.fio
grep -E "auto reclaim|v3 bulkfree|ENOSPC" /G/qemu.out 2>/dev/null | tail -3
dmesg | grep -E "auto reclaim|v3 bulkfree|ENOSPC" | tail -20
sh netvm.sh down >/dev/null 2>&1
