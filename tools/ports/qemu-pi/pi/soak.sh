#!/bin/sh
# P7 soak (docs/hypervisor.md §4), on the Pi as root, under pi.lock:
#   soak.sh HOURS [CYCLES]
# - Two Alpine guests under NVMM (A, B: smp 2, 1 GB, ssh on 2231/2232),
#   each with a 1 GB raw data disk (cache=none). In each guest a loop
#   writes 128 MB of urandom to the data disk with fsync, drops caches,
#   reads it back and compares sha256 ("N ok" / "N MISMATCH").
# - Every 45 min: kill -9 one guest's QEMU mid-I/O, restart it on the
#   same disks, check it boots and restart its loop.
# - Every hour: 10 min of host memory pressure (5.5 GB of urandom in a
#   tmpfs sized past its ~4 GB default; host 8 GB + 4 GB swap), pushing
#   guest RAM to swap.
# - Last hour: CYCLES (default 500) create/destroy cycles of a third VM
#   (netboot kernel to an initramfs shell, then kill), alongside A and B.
# Stops early on a guest crash marker, a MISMATCH or temperature >= 80 C.
# Log: /vm/soak/soak.log (one line per minute plus events).
H=${1:-6} CYC=${2:-500}
W=/vm/qemu-pi S=/vm/soak
BASE=$W/img/alpine-3.24.4-aarch64-cloudinit-r0.qcow2
K=$W/seed/id_guest
L=$S/soak.log
mkdir -p $S
log() { echo "$(date +%H:%M:%S) $*" | tee -a $L; }
port() { [ $1 = A ] && echo 2231 || echo 2232; }
gssh() { p=$(port $1); shift; ssh -n -i $K -p $p -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 alpine@127.0.0.1 "$@"; }
temp() { sysctl -n hw.sensors.bcmtemp0.temp0 | cut -d. -f1; }

start() {	# start NAME [fresh]
	R=$S/$1; mkdir -p $R
	if [ -n "$2" ]; then
		rm -f $R/disk.qcow2
		qemu-img create -q -f qcow2 -b $BASE -F qcow2 $R/disk.qcow2 4G
		cp /usr/local/share/qemu/edk2-arm-vars.fd $R/vars.fd
		[ -f $R/data.raw ] || dd if=/dev/zero of=$R/data.raw bs=1m count=1024 2>/dev/null
	fi
	qemu-system-aarch64 -M virt,gic-version=2 -accel nvmm -cpu cortex-a72 -smp 2 -m 1024 \
	  -nographic -vga none -monitor none -serial file:$R/serial.log \
	  -drive if=pflash,format=raw,readonly=on,file=/usr/local/share/qemu/edk2-aarch64-code.fd \
	  -drive if=pflash,format=raw,file=$R/vars.fd \
	  -drive if=virtio,format=qcow2,file=$R/disk.qcow2,cache=writeback \
	  -drive if=virtio,format=raw,media=cdrom,readonly=on,file=$W/img/seed.iso \
	  -drive if=virtio,format=raw,file=$R/data.raw,cache=none,aio=threads \
	  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$(port $1)-:22 -device virtio-net-pci,netdev=n0 \
	  < /dev/null >> $R/qemu.out 2>&1 &
	echo $! > $R/pid
	i=0
	while [ $i -lt 600 ]; do
		kill -0 $(cat $R/pid) 2>/dev/null || { log "$1 qemu exited at start"; return 1; }
		gssh $1 true 2>/dev/null && { log "$1 up in ${i}s"; return 0; }
		sleep 3; i=$((i+3))
	done
	log "$1 no ssh after 600s"; return 1
}

work() {	# work NAME: (re)start the guest loop, appending to /root/soak.log
	scp -q -i $K -P $(port $1) -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
	  $W/bin/soak-guest.sh alpine@127.0.0.1:/tmp/ < /dev/null
	gssh $1 "doas sh -c 'nohup sh /tmp/soak-guest.sh run >> /root/soak.log 2>&1 < /dev/null &'"
}
status() {	# status NAME -> "iter oks mismatches dmesg-errors" (empty when down)
	gssh $1 'doas sh /tmp/soak-guest.sh status' 2>/dev/null
}
crashed() { grep -qE 'Kernel panic|Internal error|Unable to handle|Oops' $S/$1/serial.log; }

pressure_on() {
	mkdir -p $S/hog; mount_tmpfs -s 5632m tmpfs $S/hog 2>/dev/null || mount -t tmpfs tmpfs $S/hog
	dd if=/dev/urandom of=$S/hog/f bs=1m count=5500 2>/dev/null &
	echo $! > $S/hog.pid
	log "pressure on (swap $(swapctl -l | awk 'NR==2{print $3}') blocks used)"
}
pressure_off() {
	kill $(cat $S/hog.pid) 2>/dev/null; sleep 1
	rm -f $S/hog/f; umount $S/hog
	log "pressure off (swap $(swapctl -l | awk 'NR==2{print $3}') blocks used)"
}

cycles() {	# cycles N: create/destroy a third VM N times
	n=0 bad=0 t0=$(date +%s)
	while [ $n -lt $1 ]; do
		n=$((n+1)); : > $S/c.serial
		qemu-system-aarch64 -M virt,gic-version=2 -accel nvmm -cpu cortex-a72 -smp 1 -m 256 \
		  -nographic -monitor none -serial file:$S/c.serial -kernel $W/img/netboot/vmlinuz-virt \
		  -initrd $W/img/netboot/initramfs-virt -append "console=ttyAMA0 rdinit=/bin/sh" \
		  < /dev/null > /dev/null 2>&1 &
		p=$! i=0
		while [ $i -lt 300 ] && ! grep -q 'Run /bin/sh' $S/c.serial; do sleep 0.1; i=$((i+1)); done
		grep -q 'Run /bin/sh' $S/c.serial || { bad=$((bad+1)); cp $S/c.serial $S/c-fail-$n.serial; }
		kill -9 $p; wait $p 2>/dev/null
	done
	log "cycles: $1 done in $(( $(date +%s)-t0 ))s, $bad failed"
}

: > $L
log "soak start: ${H} h, $CYC cycles; $(uname -v | cut -c1-50); nvmm $(kldstat | grep -c nvmm)"
for g in A B; do start $g fresh || exit 1; work $g; done
END=$(( $(date +%s) + H*3600 )); T0=$(date +%s)
last_kill=$T0 last_press=$T0 press=0 victim=A cyc_done=0
while [ $(date +%s) -lt $END ]; do
	sleep 60
	now=$(date +%s); t=$(temp)
	line="t=$(( (now-T0)/60 ))m temp=$t"
	for g in A B; do
		if crashed $g; then log "$g GUEST CRASH"; tail -40 $S/$g/serial.log >> $L; exit 2; fi
		st=$(status $g); line="$line $g:[${st:-down}]"
		set -- $st
		if [ -n "$3" ] && [ "$3" != 0 ]; then log "$line"; log "$g MISMATCH"; exit 3; fi
		if [ -z "$st" ] && ! kill -0 $(cat $S/$g/pid) 2>/dev/null; then log "$g QEMU DIED"; tail -5 $S/$g/qemu.out >> $L; exit 5; fi
	done
	log "$line"
	[ "$t" -ge 80 ] && { log "HOT $t, stopping"; break; }
	if [ $press = 0 ] && [ $((now-last_press)) -ge 3600 ]; then pressure_on; press=1; last_press=$now; fi
	if [ $press = 1 ] && [ $((now-last_press)) -ge 600 ]; then pressure_off; press=0; fi
	if [ $((now-last_kill)) -ge 2700 ]; then
		log "kill -9 $victim qemu ($(cat $S/$victim/pid))"
		kill -9 $(cat $S/$victim/pid); sleep 5
		start $victim || exit 4
		work $victim
		victim=$([ $victim = A ] && echo B || echo A); last_kill=$(date +%s)
	fi
	if [ $cyc_done = 0 ] && [ $((END-now)) -le 3600 ]; then cycles $CYC; cyc_done=1; fi
done
[ $press = 1 ] && pressure_off
[ $cyc_done = 0 ] && cycles $CYC
for g in A B; do log "$g final: $(status $g)"; gssh $g 'doas poweroff' >/dev/null 2>&1; done
sleep 30
for g in A B; do kill -0 $(cat $S/$g/pid) 2>/dev/null && { log "$g poweroff timed out"; kill $(cat $S/$g/pid); }; done
log "host: $(dmesg | grep -ciE 'panic|nvmm.*(error|fail)|vm_fault') suspicious dmesg lines; nvmm loaded $(kldstat | grep -c nvmm); exits user=$(sysctl -n debug.nvmm_exits.user)"
log "soak end"
