#!/bin/sh
# Pi-side helper for the qemu-pi tests (agent B). Lives in /vm/qemu-pi/bin.
#   vm.sh start  [-s SMP] [-m MB] [-f] [-n NAME] [-x "extra qemu args"]
#        boots the Alpine aarch64 cloud image (fresh qcow2 overlay unless -k)
#        with edk2 pflash + NoCloud seed ISO, slirp hostfwd 2222->22;
#        waits until ssh works, prints "boot_s=N". Guest keeps running.
#        env FWD=",hostfwd=tcp:127.0.0.1:3000-:3000" adds slirp forwards
#        env ACCEL=nvmm runs on the hypervisor (default: multi-threaded TCG)
#   vm.sh ssh CMD...   run a command in the guest (as alpine; doas for root)
#   vm.sh stop         poweroff (then kill) the guest
# One guest at a time; hard wall-clock limit via timeout(1).
W=/vm/qemu-pi
B=$W/img/alpine-3.24.4-aarch64-cloudinit-r0.qcow2
K=$W/seed/id_guest
SSHO="-n -i $K -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
LIMIT=${LIMIT:-3600}
ACCEL=${ACCEL:-tcg,thread=multi,tb-size=256}

cmd=$1; shift
case $cmd in
start)
	SMP=2 MEM=1024 NAME=run KEEP=0 X= WAIT=900
	while getopts s:m:n:kx:w: o; do
		case $o in
		s) SMP=$OPTARG;; m) MEM=$OPTARG;; n) NAME=$OPTARG;; k) KEEP=1;;
		x) X=$OPTARG;; w) WAIT=$OPTARG;;
		esac
	done
	[ "$MEM" -le 2048 ] || { echo "mem > 2048"; exit 1; }
	[ "$SMP" -le 4 ] || { echo "smp > 4"; exit 1; }
	if pgrep qemu-system >/dev/null; then echo "a qemu is already running"; pgrep -l qemu; exit 1; fi
	R=$W/runs/$NAME; mkdir -p $R
	if [ $KEEP = 0 ] || [ ! -f $R/disk.qcow2 ]; then
		rm -f $R/disk.qcow2
		qemu-img create -q -f qcow2 -b $B -F qcow2 $R/disk.qcow2 4G || exit 1
		cp /usr/local/share/qemu/edk2-arm-vars.fd $R/vars.fd
	fi
	: > $R/serial.log
	s=$(date +%s)
	timeout $LIMIT qemu-system-aarch64 -M virt -cpu cortex-a72 \
	  -accel $ACCEL -smp $SMP -m $MEM \
	  -nographic -vga none -monitor none -serial file:$R/serial.log \
	  -drive if=pflash,format=raw,readonly=on,file=/usr/local/share/qemu/edk2-aarch64-code.fd \
	  -drive if=pflash,format=raw,file=$R/vars.fd \
	  -drive if=virtio,format=qcow2,file=$R/disk.qcow2,cache=writeback \
	  -drive if=virtio,format=raw,media=cdrom,readonly=on,file=$W/img/seed.iso \
	  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22$FWD -device virtio-net-pci,netdev=n0 \
	  -qmp unix:$R/qmp.sock,server=on,wait=off \
	  $X < /dev/null > $R/qemu.out 2>&1 &
	echo $! > $R/timeout.pid
	echo $R > $W/runs/current
	i=0
	while [ $i -lt $WAIT ]; do
		if ! kill -0 $(cat $R/timeout.pid) 2>/dev/null; then
			echo "qemu exited"; cat $R/qemu.out; tail -20 $R/serial.log; exit 1
		fi
		if grep -qE 'Kernel panic|Internal error|Unable to handle|Oops' $R/serial.log; then
			echo "guest crash"; tail -40 $R/serial.log; exit 2
		fi
		if ssh $SSHO alpine@127.0.0.1 true 2>/dev/null; then
			e=$(( $(date +%s)-s ))
			echo "boot_s=$e"; exit 0
		fi
		sleep 3; i=$((i+3))
	done
	echo "no ssh after ${WAIT}s"; tail -20 $R/serial.log; exit 3
	;;
ssh)
	exec ssh $SSHO alpine@127.0.0.1 "$@"
	;;
stop)
	R=$(cat $W/runs/current); tp=$(cat $R/timeout.pid)
	ssh $SSHO alpine@127.0.0.1 doas poweroff 2>/dev/null
	i=0
	while kill -0 $tp 2>/dev/null && [ $i -lt 90 ]; do sleep 2; i=$((i+2)); done
	if kill -0 $tp 2>/dev/null; then
		echo "poweroff timed out; killing"; kill $tp; sleep 3
	fi
	echo "stopped after ${i}s"
	;;
*)
	echo "usage: vm.sh start|ssh|stop"; exit 1;;
esac
