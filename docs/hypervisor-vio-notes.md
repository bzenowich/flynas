# In-kernel virtio devices (arm64 NVMM) — notes

Code: `dragonfly/sys/dev/virtual/nvmm/aarch64/nvmm_aarch64_vio.c`, tap hook in
`sys/net/tap/if_tap.c` (`tap_kattach`/`tap_kdetach`), QEMU side
`target/arm/nvmm/nvmm-vdev.c`. Context: docs/hypervisor.md.

## Usage

    -object nvmm-vdev,id=n0,dev=net,ifname=tap60,mac=52:54:00:12:34:56,slot=31
    -object nvmm-vdev,id=d0,dev=blk,file=/vm/disk.img,readonly=off,serial=abc,slot=30

Slot N = virt's virtio-mmio transport N: window 0x0a000000 + N*0x200, SPI
INTID 48+N. The board already has DT nodes for all 32 transports; the kernel
answers the window before QEMU's empty transport sees it. `-device
virtio-*-device` fills slots from 31 downward, so do not mix the two on one
slot. Requires `nvmm-arm-gic`. The VDEV op goes from a machine-init-done
notifier that runs after the GIC's (the notifier list runs newest first).

## Transport

virtio-mmio v2 only (no legacy), split rings, VERSION_1 + EVENT_IDX +
INDIRECT_DESC. Config generation is always 0 because config never changes.
The interrupt is a level (InterruptStatus != 0) passed to `vgic_irq_set` on
each edge under `irqlk`. A guest that corrupts a ring (bad idx, head, chain,
or address) gets DEVICE_NEEDS_RESET plus a config interrupt; the queue then
stays dead until Status=0.

## net (tap)

- Features: MAC, STATUS (link always up), MRG_RXBUF. No csum or TSO, and the
  header is ignored on TX.
- TX: the QueueNotify write runs in the vCPU thread, which copies frames into
  mbufs and calls `if_input` in batches of 32, as `tapwrite` does.
- RX: the tap's `if_start` calls `vnet_start` under the ifnet serializer.
  When the guest has no buffers, the frame is prepended, the queue is marked
  oactive and avail_event is armed. The guest's RX notify then does
  clr_oactive + `ifsq_devstart`.
- The kernel's fp reference keeps the tap open, so it cannot be destroyed
  under the device (`tap_clone_destroy` returns EBUSY).

## blk (regular file)

- Features: SEG_MAX 254, BLK_SIZE 512, TOPOLOGY (4K physical), FLUSH,
  optionally RO. GET_ID returns `serial`. Capacity is st_size/512 at create.
- 4 kthreads per disk pop requests and do `fo_read`/`fo_write` with
  O_FOFFSET. Guest pages are held for up to 256 pages at a time and passed
  as DMAP iovecs, so there is no bounce copy.
- FLUSH follows fsync(2): `vm_object_page_clean`, `VOP_FSYNC(MNT_WAIT)`,
  `buf_fsync`. Writes are not ordered against each other; the guest orders
  them with FLUSH, as virtio requires.
- A Status=0 or system reset drains in-flight requests before releasing the
  rings.

## Open issues

- `vm_fault_page` may sleep in `if_start` (netisr) on a page-cache miss. It
  is cheap while guest RAM is resident, but blocks on swap-in.
- The page cache and ring holds pin the old page if QEMU remaps guest RAM
  under a live queue. They are flushed on queue disable and reset.
- Not implemented: DISCARD, WRITE_ZEROES, multiqueue, packed rings, legacy
  v1, live resize, hot unplug (object-del refused).
- edk2 `VirtioMmioDeviceLib`: believed to support v2 (virtio 1.0, added
  around edk2-stable2021xx), but **unverified**. Check before relying on it
  for UEFI boot from a vio disk.
