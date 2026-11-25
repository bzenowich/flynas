#!/bin/sh
# T5 on the Pi (run under pi.lock): kept "bench" guest, smp 4 / 2 GB, with
# data/d.raw (vdc) and data/d.qcow2 (vdd); runs diskbench-guest.sh as root,
# then checks the raw image's sha256 from the host after poweroff.
# ACCEL is passed on to vm.sh.
B=/vm/qemu-pi/bin; V="sh $B/vm.sh"; D=/vm/qemu-pi/data
SSHO="-i /vm/qemu-pi/seed/id_guest -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
echo "== $(date) accel=${ACCEL:-tcg}"
X="-drive if=virtio,format=raw,file=$D/d.raw,cache=none,aio=threads -drive if=virtio,format=qcow2,file=$D/d.qcow2,cache=none,aio=threads"
cp /usr/local/share/qemu/edk2-arm-vars.fd /vm/qemu-pi/runs/bench/vars.fd  # device set differs from the last run
LIMIT=3000 $V start -k -s 4 -m 2048 -n bench -w 900 -x "$X" || exit 1
scp $SSHO $B/diskbench-guest.sh alpine@127.0.0.1:/tmp/ < /dev/null
$V ssh 'lsblk -d -o NAME,SIZE | grep vd; doas sh /tmp/diskbench-guest.sh' 2>&1
$V ssh 'doas poweroff' >/dev/null 2>&1; sleep 15; $V stop
echo "host raw: $(dd if=$D/d.raw bs=1m count=1024 2>/dev/null | sha256)"
/usr/local/bin/qemu-img check $D/d.qcow2 | tail -1
sysctl hw.sensors.bcmtemp0.temp0
