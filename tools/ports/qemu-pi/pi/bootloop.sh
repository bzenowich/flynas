#!/bin/sh
# T3 exit criterion driver (runs on the HOST): N boots of the Alpine aarch64
# cloud image at -smp S. Boot 1 is a fresh overlay (cloud-init first boot),
# boots 2..N reuse the disk (-k). Takes pi.lock per boot, stops at the first
# failure, guest crash marker, Pi ssh failure or temperature >= 80 C.
#   bootloop.sh SMP N [MEM]
# After boot 1 cloud-init is disabled (/etc/cloud/cloud-init.disabled), so
# boots 2..N measure the plain OS boot (Alpine reruns all cloud-init stages,
# ~4 min under TCG, on every boot otherwise).
# Results: tools/ports/qemu-pi/results/t3-loop-smpS.log (with ACCEL=nvmm:
# p4-loop-smpS.log; the accelerator is passed on to vm.sh)
S=$1 N=$2 MEM=${3:-1024}
D=/home/bz/code/flynas/dfly
cd $D || exit 1
P="ssh -F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 -o UserKnownHostsFile=tools/pisd/known_hosts root@192.168.25.194"
ACCEL=${ACCEL:-tcg,thread=multi,tb-size=256}
case $ACCEL in nvmm*) L=tools/ports/qemu-pi/results/p4-loop-smp$S.log;;
*) L=tools/ports/qemu-pi/results/t3-loop-smp$S.log;; esac
echo "# $(date) bootloop smp=$S n=$N mem=$MEM accel=$ACCEL" >> $L
i=1
while [ $i -le $N ]; do
	k=-k; [ $i = 1 ] && k=
	out=$(flock -w 1800 tools/locks/pi.lock timeout 1500 $P sh <<EOF 2>&1
t=\$(sysctl -n hw.sensors.bcmtemp0.temp0 | cut -d. -f1)
if [ "\$t" -ge 80 ]; then echo "HOT \$t"; exit 9; fi
ACCEL=$ACCEL LIMIT=1400 sh /vm/qemu-pi/bin/vm.sh start -s $S -m $MEM -n loop$S -w 1200 $k; rc=\$?
if [ \$rc = 0 ]; then
  [ $i = 1 ] && sh /vm/qemu-pi/bin/vm.sh ssh 'doas touch /etc/cloud/cloud-init.disabled'
  sh /vm/qemu-pi/bin/vm.sh ssh 'nproc; doas dmesg | grep -ciE "segfault|illegal instruction|undefined instruction|unhandled|oops|bug:|call trace"' | tr '\n' ' '
fi
tr -cd '[:print:]\n' < /vm/qemu-pi/runs/loop$S/serial.log | grep -iE 'panic|oops|illegal|undefined instr|segfault|call trace' | head -5
sh /vm/qemu-pi/bin/vm.sh stop
echo "temp=\$(sysctl -n hw.sensors.bcmtemp0.temp0)"
exit \$rc
EOF
)
	rc=$?
	echo "boot $i rc=$rc $(echo "$out" | tr '\n' ' ')" >> $L
	[ $rc = 0 ] || { echo "STOP at boot $i (rc=$rc)" >> $L; exit 1; }
	i=$((i+1))
done
echo "# $(date) done" >> $L
