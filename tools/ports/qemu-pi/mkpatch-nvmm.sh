#!/bin/sh
# Regenerate patches/0020-nvmm-aarch64.patch from build/qemu-9.2.4 against
# the pristine copies in build/nvmm-orig (and the new target/arm/nvmm files).
cd "$(dirname "$0")/build" || exit 1
P=../patches/0020-nvmm-aarch64.patch
{
cat <<'H'
NVMM accelerator for aarch64 hosts (DragonFly arm64 NVMM).
target/arm/nvmm/nvmm.c follows target/i386/nvmm (accel, memory listener)
and target/arm/hvf (run loop, PSCI, WFI, vtimer).  virt: GICv2 only, no
PMU, no EL2/EL3/MTE, PA bits clamped to the kernel's IPA width.  See
dfly/docs/hypervisor.md §3.6 and §7 (P4).  Stage B: nvmm-gic.c, the
in-kernel GICv2 (§3.5).  nvmm-vdev.c: the kernel's virtio-mmio net/blk/fs
devices (§3.7), with its -object type in qapi/qom.json.

H
for f in meson.build target/arm/meson.build target/arm/cpu.c hw/arm/virt.c qapi/qom.json; do
    diff -u --label a/$f --label b/$f nvmm-orig/$f qemu-9.2.4/$f
done
for f in target/arm/nvmm/meson.build target/arm/nvmm/nvmm_arm.h target/arm/nvmm/nvmm.c \
         target/arm/nvmm/nvmm-gic.c target/arm/nvmm/nvmm-vdev.c; do
    diff -u --label /dev/null --label b/$f /dev/null qemu-9.2.4/$f
done
} > $P
wc -l $P
