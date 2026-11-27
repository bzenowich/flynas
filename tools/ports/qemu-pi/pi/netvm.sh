#!/bin/sh
# Network-test guest on the Pi, as root:  netvm.sh up [ACCEL] | down
# Alpine, 4 vCPU / 2 GB like an app VM. eth0 = slirp (ssh on 2241, apk);
# eth1 = tap on the FlyNAS flynas0 NAT bridge, 10.77.0.60, the path app VMs
# use. pf rdr forwards genet0 port 5401 (tcp+udp) to the guest's
# netbench.py server, as a FlyNAS port forward does.
# One assignment per line: DragonFly's sh expands a line's words before
# assigning (G=$N/G on N's line gave /G).
W=/vm/qemu-pi
N=/vm/netbench
G=$N/G
BASE=$W/img/alpine-3.24.4-aarch64-cloudinit-r0.qcow2 K=$W/seed/id_guest
HELPER=/usr/local/flynas/bin/flynas-helper
gssh() { ssh -n -i $K -p 2241 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 alpine@127.0.0.1 "$@"; }
case $1 in
up)
	A=${2:-nvmm}
	$HELPER netbridge up genet0 >/dev/null || exit 1
	ifconfig tap60 create 2>/dev/null; ifconfig tap60 up; ifconfig flynas0 addm tap60 2>/dev/null
	mkdir -p $G; rm -f $G/disk.qcow2
	qemu-img create -q -f qcow2 -b $BASE -F qcow2 $G/disk.qcow2 4G
	cp /usr/local/share/qemu/edk2-arm-vars.fd $G/vars.fd
	Q=qemu-system-aarch64; [ $A = tcg ] && Q=qemu-system-aarch64.tcg
	# VNET=1: eth1 is the kernel's virtio-net (nvmm-vdev) instead of QEMU's.
	# VBLK=FILE: a raw disk on the kernel's virtio-blk (the guest's vdb or
	# vdc), serial "vblk0".
	N1="-netdev tap,id=n1,ifname=tap60,script=no,downscript=no -device virtio-net-pci,netdev=n1,mac=52:54:00:77:00:60,rx_queue_size=1024"
	[ -n "$VNET" ] && N1="-object nvmm-vdev,id=vn1,dev=net,ifname=tap60,mac=52:54:00:77:00:60,slot=31"
	[ -n "$VBLK" ] && N1="$N1 -object nvmm-vdev,id=vb0,dev=blk,file=$VBLK,serial=vblk0,slot=30"
	# QBLK=FILE: the same disk on QEMU's virtio-blk-pci, for comparison.
	[ -n "$QBLK" ] && N1="$N1 -drive if=none,id=qb0,format=raw,file=$QBLK,cache=writeback,aio=threads -device virtio-blk-pci,drive=qb0,serial=vblk0"
	CPU=cortex-a72; [ $A = tcg ] && CPU=max
	$Q -M virt,gic-version=2 -accel $A -cpu $CPU -smp 4 -m 2048 \
	  -nographic -vga none -monitor none -serial file:$G/serial.log \
	  -drive if=pflash,format=raw,readonly=on,file=/usr/local/share/qemu/edk2-aarch64-code.fd \
	  -drive if=pflash,format=raw,file=$G/vars.fd \
	  -drive if=virtio,format=qcow2,file=$G/disk.qcow2,cache=writeback \
	  -drive if=virtio,format=raw,media=cdrom,readonly=on,file=$W/img/seed.iso \
	  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2241-:22 -device virtio-net-pci,netdev=n0 \
	  $N1 \
	  $QARGS < /dev/null >> $G/qemu.out 2>&1 &
	echo $! > $G/pid
	i=0; until gssh true 2>/dev/null; do sleep 3; i=$((i+3)); [ $i -gt 900 ] && { echo "no ssh"; exit 1; }; done
	echo "guest up in ${i}s ($A)"
	scp -q -i $K -P 2241 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR $N/netbench.py alpine@127.0.0.1:/tmp/ < /dev/null
	gssh "doas sh -c 'apk add -q python3 >/dev/null; ip link set eth1 up; ip addr add 10.77.0.60/24 dev eth1; ip route add 192.168.25.0/24 via 10.77.0.1 dev eth1; nohup python3 /tmp/netbench.py server 5401 > /tmp/nb.log 2>&1 < /dev/null &'"
	printf 'rdr pass on genet0 inet proto tcp to port 5401 -> 10.77.0.60 port 5401\nrdr pass on genet0 inet proto udp to port 5401 -> 10.77.0.60 port 5401\n' | pfctl -q -a flynas-fwd -f -
	sleep 2; gssh "cat /tmp/nb.log; ip -br addr show eth1"
	;;
down)
	[ -f $G/pid ] && kill $(cat $G/pid) 2>/dev/null; sleep 2
	pfctl -q -a flynas-fwd -F rules 2>/dev/null
	ifconfig tap60 destroy 2>/dev/null
	$HELPER netbridge down >/dev/null
	echo down ;;
esac
