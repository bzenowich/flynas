# on the Pi: sh seqtest.sh vio|qemu [WORKERS] -- remount the RAID6 (cold
# cache), boot the guest, run fio seqread/seqwrite/randr4k on vblk0
cd /vm/netbench; sh netvm.sh down >/dev/null 2>&1; sleep 1
[ -n "$2" ] && sysctl debug.nvmm_vio.blk_workers=$2 >/dev/null
umount /mnt/r6 && mount -t hammer2 /dev/da0s1:/dev/da1s1:/dev/da2s1:/dev/da3s1@VBLK /mnt/r6 || exit 1
if [ "$1" = qemu ]; then export QBLK=/mnt/r6/vblk0.raw; else export VBLK=/mnt/r6/vblk0.raw; fi
VNET=1 sh netvm.sh up nvmm >/dev/null 2>&1
K=/vm/qemu-pi/seed/id_guest; GO="-i $K -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
ssh -n $GO -p 2241 alpine@127.0.0.1 'doas apk add -q fio >/dev/null 2>&1; D=/dev/$(for b in /sys/block/vd*; do [ "$(cat $b/serial)" = vblk0 ] && basename $b; done)
for t in "seqread --rw=read --bs=1M --iodepth=16" "seqread2 --rw=read --bs=1M --iodepth=16" "seqr128k --rw=read --bs=128k --iodepth=4" "seqwrite --rw=write --bs=1M --iodepth=16"; do set -- $t; n=$1; shift
doas fio --name=$n --filename=$D --direct=1 --ioengine=libaio --runtime=12 --time_based --size=4G --output-format=terse --terse-version=3 "$@" 2>/dev/null | awk -F";" -v n=$n "{printf \"%-9s r %6.1f MB/s  w %6.1f MB/s\n\", n, \$7/1024, \$48/1024}"; done'
sh netvm.sh down >/dev/null 2>&1
