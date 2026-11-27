#!/bin/sh
# virtio-fs test guest on the Pi, as root:  fsvm.sh up | down | ssh CMD
# Alpine, 4 vCPU / 2 GB like an app VM, eth0 = slirp only (ssh on 2242,
# apk): no tap, no pf, so FlyNAS's port forwards stay as they are.
# SHARE (default /data/r6pi/vfstest) is the kernel's virtio-fs, tag vfs0,
# slot 29 (hypervisor.md §3.8); in the guest: mount -t virtiofs vfs0 /mnt.
# VBLK=FILE adds a raw disk on the kernel's virtio-blk (slot 30) for a
# comparison on the same host file system.  Q= the QEMU binary.
# One assignment per line: DragonFly's sh expands a line's words before
# assigning (G=$N/G on N's line gives /G).
W=/vm/qemu-pi
N=/vm/vfs
G=$N/G
BASE=$W/img/alpine-3.24.4-aarch64-cloudinit-r0.qcow2
K=$W/seed/id_guest
SHARE=${SHARE:-/data/r6pi/vfstest}
Q=${Q:-$N/qemu-system-aarch64.vfs}
gssh() { ssh -i $K -p 2242 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 alpine@127.0.0.1 "$@"; }
case $1 in
up)
	mkdir -p $G $SHARE; rm -f $G/disk.qcow2
	qemu-img create -q -f qcow2 -b $BASE -F qcow2 $G/disk.qcow2 4G
	cp /usr/local/share/qemu/edk2-arm-vars.fd $G/vars.fd
	X="-object nvmm-vdev,id=f0,dev=fs,file=$SHARE,tag=vfs0,slot=29"
	[ -n "$NOFS" ] && X=
	[ -n "$VBLK" ] && X="$X -object nvmm-vdev,id=vb0,dev=blk,file=$VBLK,serial=vblk0,slot=30"
	# DIRECT=1: boot the image's kernel and initramfs (copied to $N/boot)
	# without the firmware.
	set -- -drive if=pflash,format=raw,readonly=on,file=/usr/local/share/qemu/edk2-aarch64-code.fd -drive if=pflash,format=raw,file=$G/vars.fd
	[ -n "$DIRECT" ] && set -- -kernel $N/boot/vmlinuz-virt -initrd $N/boot/initramfs-virt -append "root=LABEL=/ modules=sd-mod,ext4 console=ttyAMA0"
	$Q -L /usr/local/share/qemu -M virt,gic-version=2 -accel nvmm -cpu cortex-a72 -smp 4 -m 2048 \
	  -nographic -vga none -monitor none -serial file:$G/serial.log "$@" \
	  -drive if=virtio,format=qcow2,file=$G/disk.qcow2,cache=writeback \
	  -drive if=virtio,format=raw,media=cdrom,readonly=on,file=$W/img/seed.iso \
	  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2242-:22 -device virtio-net-pci,netdev=n0 \
	  $X $QARGS < /dev/null >> $G/qemu.out 2>&1 &
	echo $! > $G/pid
	i=0; until gssh -n true 2>/dev/null; do sleep 3; i=$((i+3)); [ $i -gt 600 ] && { echo "no ssh"; exit 1; }; done
	echo "guest up in ${i}s"
	;;
ssh)
	shift; gssh "$@" ;;
down)
	gssh -n 'doas poweroff' 2>/dev/null
	i=0; while [ -f $G/pid ] && kill -0 $(cat $G/pid) 2>/dev/null && [ $i -lt 60 ]; do sleep 2; i=$((i+2)); done
	[ -f $G/pid ] && kill $(cat $G/pid) 2>/dev/null
	rm -f $G/pid
	echo down ;;
esac
