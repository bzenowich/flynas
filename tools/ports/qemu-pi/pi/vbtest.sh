# on the Pi: sh vbtest.sh vio|qemu  -- boots the guest and runs fio.sh on the vblk0 disk
cd /vm/netbench; sh netvm.sh down >/dev/null 2>&1
if [ "$1" = qemu ]; then export QBLK=/mnt/r6/vblk0.raw; else export VBLK=/mnt/r6/vblk0.raw; fi
VNET=1 QARGS="-monitor unix:/tmp/qm.sock,server,nowait" sh netvm.sh up nvmm 2>&1 | tail -1
K=/vm/qemu-pi/seed/id_guest; GO="-i $K -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
scp -q $GO -P 2241 /vm/netbench/fio.sh alpine@127.0.0.1:/tmp/ </dev/null
ssh -n $GO -p 2241 alpine@127.0.0.1 'doas apk add -q fio >/dev/null 2>&1; D=/dev/$(for b in /sys/block/vd*; do [ "$(cat $b/serial)" = vblk0 ] && basename $b; done); echo dev=$D; sh /tmp/fio.sh $D'
