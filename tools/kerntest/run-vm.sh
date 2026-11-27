#!/bin/sh
# Boot a virt guest with three delete-capable CAM disks and run vmtest.sh:
#   da0  AHCI ide-hd, discard=unmap        -> ATA_TRIM path (XPT_TRIM)
#   usb-storage (umass), discard=unmap     -> UNMAP
#   usb-uas + scsi-hd, max_unmap_size=64k  -> UNMAP split over commands
# QEMU punches holes in the raw images for deletes; the image sizes on
# disk are printed at the end.
#   run-vm.sh WORK [KERNEL]   (WORK gets a copy of tools/r6w/root)
# KERNEL defaults to tools/kobj/ARM64_VIRT/kernel.bin, which needs
# `device uas` (in ARM64_VIRT since fork commit "ARM64_VIRT: device uas").
set -e
D=$(cd "$(dirname "$0")/../.." && pwd)
T="$D/tools/arm-smoke"
W=${1:?usage: run-vm.sh WORK [KERNEL]}
K=${2:-$D/tools/kobj/ARM64_VIRT/kernel.bin}
mkdir -p "$W"
W=$(cd "$W" && pwd)
R="$W/root"
[ -d "$R/etc" ] || cp -a "$D/tools/r6w/root" "$R"
printf '/dev/vbd0\t/\tufs\trw\t1\t1\n' > "$R/etc/fstab"
printf 'hostname="arm64-virt"\n' > "$R/etc/rc.conf"
mkdir -p "$R/root/kerntest"
for f in kqudata dtrim blkpat vmtest.sh; do
	install -m 755 "$D/tools/kerntest/$f" "$R/root/kerntest/$f"
done
"$D/bin/arm-mkimg" -s 400m "$R" "$W/root.img"
for d in sata usb uas; do
	rm -f "$W/$d.img"
	truncate -s 64m "$W/$d.img"
done
ARM_VM_ARGS="-nic none
    -drive if=none,file=$W/root.img,format=raw,id=d0
    -device virtio-blk-pci,drive=d0
    -drive if=none,file=$W/sata.img,format=raw,id=d1,discard=unmap
    -device ahci,id=ahci -device ide-hd,drive=d1,bus=ahci.0
    -device qemu-xhci,id=xhci
    -drive if=none,file=$W/usb.img,format=raw,id=d2,discard=unmap
    -device usb-storage,drive=d2,bus=xhci.0
    -device usb-uas,id=uas,bus=xhci.0
    -drive if=none,file=$W/uas.img,format=raw,id=d3,discard=unmap
    -device scsi-hd,bus=uas.0,scsi-id=0,lun=0,drive=d3,max_unmap_size=65536" \
    "$T/vmexpect.py" -w "${WAIT:-900}" "${EXP:-$D/tools/kerntest/vmtest.exp}" -- \
    -m 2G -t 0 -a "vfs.root.mountfrom=ufs:vbd0" "$K" || rc=$?
du -k "$W"/sata.img "$W"/usb.img "$W"/uas.img
exit ${rc:-0}
