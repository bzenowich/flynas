# Hardware virtualization on the Pi: an NVMM backend for arm64

Status: plan, 2026-11-24. Nothing here is implemented yet.

FlyNAS app VMs on the Pi currently run under QEMU's TCG emulation
(`docs/qemu.md`). That works, but guest CPU work is 3–17× slower than the
bare Pi:
- An Alpine guest takes about 190 s to boot.
- Docker unpacks one image layer in minutes.
- Installing Forgejo takes tens of minutes.

The Cortex-A72 and the BCM2711's GIC-400 both have the ARMv8
virtualization extensions. This plan adds an aarch64 backend to
DragonFly's NVMM and an NVMM accelerator to QEMU's arm target. Guests
would then run their own code on the CPU at native speed, with QEMU
emulating only the devices.

## 1. Goals and non-goals

**Goals**
- `qemu-system-aarch64 -M virt,gic-version=2 -accel nvmm -cpu host` boots
  edk2 + Alpine aarch64 on the Pi 4 with 1–4 vCPUs.
- Guest CPU-bound work within 10% of native.
  - Exit test: xz/gzip from T4 in `docs/qemu.md`.
- Alpine boots to ssh in under 30 s.
- The Forgejo docker pull, extract and first HTTP 200 take under 5 min
  (TCG: about 25 min).
- FlyNAS picks NVMM automatically when `/dev/nvmm` exists and falls back to
  TCG otherwise.
- No change to x86 NVMM behaviour. The MI NVMM changes are boot-tested on
  h2dev (`bin/arm-x86build`).

**Non-goals (for now)**
- Nested virtualization and a 32-bit guest EL1.
- Guest PMU and debug registers: they're trapped and reported as absent.
- SVE: the A72 doesn't have it.
- Live migration, device assignment and an IOMMU (the Pi has none
  usable).
- VHE (ARMv8.1) hosts. The A72 is ARMv8.0, so the host kernel stays at EL1
  and the hypervisor is a small EL2 "nVHE" world switcher. A later VHE path
  for newer boards is possible but isn't designed here.

## 2. Starting point (verified 2026-11-24)

### 2.1 Hardware
- **CPU:** 4× Cortex-A72 r0p3, ARMv8.0-A, 4 KB/64 KB granules.
  - EL2 is implemented. The Pi's stock armstub enters the kernel at EL2;
    `console.log` shows "aarch64: entered at EL2".
  - Secondary cores are released by spin-table into `mpentry`, which also
    runs `enter_kernel_el`. So the APs install the hyp stub too if they
    start at EL2.
  - **Verify per CPU.** P0 records the EL for every CPU, not only the
    BSP.
- **Physical address size:** the A72 PARange is 44 bits. Stage 2 uses a
  39-bit IPA (512 GB), a 4 KB granule, starting at level 1 with a single
  root table (VTCR_EL2 T0SZ=25, SL0=1; no concatenation). That's enough
  for 8 GB of host RAM and the virt machine's memory map. (P1 changed this
  from a 40-bit IPA with a concatenated two-page root: one page is
  simpler, and 512 GB of guest physical space is plenty.)
- **GIC-400 (GICv2 with virtualization extensions).** DTB
  `/soc/interrupt-controller@40041000`, `reg`:

  | Region | SoC address | ARM physical (low-peripheral map) |
  |---|---|---|
  | GICD (distributor) | 0x40041000 | 0xff841000 |
  | GICC (CPU interface) | 0x40042000 | 0xff842000 |
  | GICH (virtual interface control, list registers) | 0x40044000 | 0xff844000 |
  | GICV (virtual CPU interface) | 0x40046000 | 0xff846000 |

  - The maintenance interrupt is PPI 9 (`interrupts = <1 9 0xf04>`).
  - The GIC-400 has 4 list registers (read GICH_VTR to confirm).
- **Generic timer** (`/timer`):
  - PPIs: secure physical 13, non-secure physical 14, virtual 11,
    hypervisor 10.
  - The counter runs at 54 MHz.
- **No firmware PSCI or SMCCC** with the stock armstub (dfly-arm.md
  §Hardware facts). The guest's PSCI is provided by us, through HVC to
  the hypervisor and then to QEMU.

### 2.2 Kernel (fork `arm64` branch)
- **`locore.s` `enter_kernel_el`.** At EL2 it:
  - sets HCR_EL2=RW, VPIDR/VMPIDR, CPTR_EL2 with no traps, HSTR=0;
  - sets CNTHCTL_EL2 to grant EL1 the physical counter *and* the physical
    timer, with CNTVOFF=0 and VTTBR=0;
  - installs `hyp_stub_vectors` in VBAR_EL2, then drops to EL1h.
  - `boot_el` records the BSP's EL.
- **`hyp_stub.S`.** The only live vector is "synchronous from 64-bit
  EL1": `msr vbar_el2, x0; eret`. So EL1 can install new EL2 vectors
  with `hvc #0` and x0 = the physical address of the new vector table.
  This is the hook the hypervisor loads through. It works the same way as
  FreeBSD's stub, so it needs no changes beyond what P0 adds.
- **`gtimer.c`: the host uses the EL1 *virtual* timer** (CNTV_*, PPI 11)
  for its per-CPU interrupt timer. A guest needs that timer, so P0 moves
  the host to the physical timer.
- **`pmap.c`** (2569 lines, written for the port) only knows stage-1
  formats. There is no stage-2 support yet.
- **NVMM** (`sys/dev/virtual/nvmm`) is NetBSD's NVMM with a DragonFly OS
  layer.
  - `nvmm.c`, `nvmm_dragonfly.c` and `nvmm_internal.h` are machine-
    independent. Machines, vCPUs, guest memory as a `vmspace`, the ioctl
    ABI, and fault handling through `os_vmspace_fault()` → `vm_fault()`
    all live there.
  - Backends implement `struct nvmm_impl`: ident, init/fini, capability,
    machine create/destroy/configure, vcpu create/destroy/configure,
    get/setstate and `vcpu_run`.
  - Only `nvmm_x86_svm` and `nvmm_x86_vmx` exist.
  - On x86 the guest vmspace's pmap is switched to the EPT/NPT format by
    `pmap_ept_transform` / `pmap_npt_transform`
    (`platform/pc64/x86_64/pmap.c`). The backend flushes TLBs using the
    pmap's `pm_invgen` generation counter.
  - The ioctl structures include `nvmm_x86.h`, so the ABI is arch-specific
    by design.
- **`lib/libnvmm`:** `libnvmm.c` is MI. `libnvmm_x86.c` (3500 lines) is
  mostly the x86 instruction emulator for MMIO.
- **QEMU 9.2.4:**
  - NVMM support exists only as `target/i386/nvmm` (1300 lines).
  - Meson enables nvmm only for x86 targets.
  - `target/arm/hvf/hvf.c` (2300 lines) is an EL1-only arm accelerator. It
    uses QEMU's userland GIC, PSCI emulation and vtimer handling, and is
    the template for the arm NVMM accelerator.

### 2.3 Development without the Pi
QEMU's `virt` machine with `virtualization=on,gic-version=2` emulates EL2
and the GICv2 virtualization extensions under TCG. `bin/arm-vm` already
boots our kernel at EL2 that way (dfly-arm.md). This gives a slow but
debuggable loop: gdbstub, no risk to the Pi, nested TCG. Every phase runs
there first, and only then on the Pi.

## 3. Design

### 3.1 Split: EL1 kernel module + EL2 world switcher
- **`nvmm.ko` gains `aarch64/nvmm_aarch64.c` at EL1.** It's an
  `nvmm_impl` that handles VMIDs, stage-2 setup, vCPU state, exit
  decoding, the vtimer and virtual IRQ injection, and the vGIC (P5).
- **`aarch64/nvmm_aarch64_hypasm.S` runs at EL2** (`nvmm_aarch64_hyp.c` installs it).
  This code is deliberately tiny:
  - **Vectors:** an EL2 vector table, loaded at module init on every CPU
    through the stub's `hvc #0`. Unload restores `hyp_stub_vectors`.
  - **Hypercalls from the host:**
    - `HYP_RUN(vcpu_ctx_pa)`: save host EL1 state, load guest state,
      enter the guest, and on the next trap save the guest, restore the
      host and return an exit code plus ESR/FAR/HPFAR.
    - `HYP_TLBI_VMID(vmid, ipa)` and `HYP_TLBI_ALL(vmid)`: stage-2
      invalidation. EL1 can't issue `TLBI IPAS2E1IS`.
    - `HYP_READ_ICH`: read GIC virtualization state, if GICH isn't mapped
      at EL1.
    - `HYP_RESET`: reinstall the stub on unload.
  - **Its own address space:** EL2 has one translation regime (TTBR0_EL2,
    48-bit, no ASIDs). As built in P1, EL2's tables **identity-map all
    of RAM** (`dump_avail`, normal write-back, 1 GB/2 MB blocks where
    aligned), so every pointer the runtime handles is a physical address:
    the per-CPU area in TPIDR_EL2, vCPU contexts, stage-2 roots. Device
    pages (GICH, for Stage B) get 4 KB device mappings when needed. EL2
    runs with MMU and caches on. Running with MMU off would make every
    access Device-nGnRnE and break coherency with the host's cached
    writes.
    - **The runtime runs at its physical address.** A module's text is
      not physically contiguous, so `hyp_install()` copies everything
      between `hyp_code_start` and `hyp_code_end` into contiguous pages,
      cleans them to PoC (the init vectors run with EL2's MMU off) and
      runs it there. That code is position independent: `adr`/`adrp` and
      its own literal pool, no calls out.
    - **Why not kern_hyp_va** (the original plan: EL2 VA = kernel VA with
      the top bits cleared, as Linux and FreeBSD do): it needs the hyp
      text mapped at its masked KVA and every shared object mapped
      twice. The identity map is one loop over `dump_avail` and leaves
      nothing to keep in sync. The cost: EL2 can reach all of RAM, which
      is fine, because EL1 is the trusted host anyway (no pKVM-style
      isolation is a goal).
- **Why nVHE, not a "host at EL2" design:** the A72 has no VHE, so the
  host kernel can't run at EL2 without rewriting every EL1 system register
  access. nVHE keeps the kernel unchanged except for the timer (P0).

### 3.2 World switch (EL2, HYP_RUN)
- **Save host:**
  - EL1 sysregs the guest will clobber: SCTLR, TTBR0/1, TCR, MAIR, AMAIR,
    CONTEXTIDR, TPIDR_EL0/EL1, TPIDRRO_EL0, VBAR, ESR, FAR, AFSR0/1,
    PAR, CPACR, SP_EL0/EL1, ELR_EL1, SPSR_EL1, CSSELR, CNTKCTL, MDSCR;
  - x19–x30 and sp.
- **FP/SIMD:** saved eagerly by the EL1 side before `HYP_RUN`, using the
  kernel's existing `fpu` save helpers. Lazy switching is a later
  optimisation.
- **Load guest:**
  - the same sysregs plus x0–x30, PC (ELR_EL2), PSTATE (SPSR_EL2);
  - VTTBR_EL2 = VMID<<48 | stage-2 root;
  - VTCR_EL2;
  - HCR_EL2 = VM | SWIO | PTW | FMO | IMO | AMO | TSC | TWI | TWE | TSW |
    TAC | TIDCP | TACR | (VI/VF/VSE, which EL1 sets for injection) | RW;
  - CPTR_EL2 (no FP trap, since we switch FP eagerly);
  - MDCR_EL2: trap PMU (TPM, TPMCR) and debug (TDE, TDA, TDOSA, TDRA);
  - CNTHCTL_EL2: EL1PCEN=0 and EL1PCTEN=1, so the guest can read the
    physical counter but not program the host's physical timer;
  - CNTVOFF_EL2 = the per-VM offset;
  - the guest's CNTV_CVAL/CTL;
  - VPIDR/VMPIDR (the guest MPIDR is the vCPU index in Aff0).
- **Return:** `eret` to guest EL1.
- **Exit:** the EL2 vector saves guest state into the vCPU context, reads
  ESR_EL2, FAR_EL2 and HPFAR_EL2, restores the host and `eret`s back to
  EL1 just after the `hvc`.
- **Host interrupts while the guest runs:** IMO=1 routes physical IRQs to
  EL2, so a host interrupt causes an exit with `EXIT_IRQ`. EL1 then
  unmasks, lets the interrupt run and loops. That also covers host
  preemption: the host tick (CNTP, after P0) always gets through.
- **Errata:**
  - **Cortex-A72 1319367** ("speculative AT may use an out-of-context
    regime"): order the switch the way Linux's `ARM64_WORKAROUND_SPECULATIVE_AT`
    does. Set the guest's SCTLR/TCR last, with EPDx set while switching.
  - Check the A72 r0p3 erratum list against Linux's
    `arch/arm64/Kconfig` before P1. This is a hardware fact, so taking it
    from Linux or FreeBSD is fine.

### 3.3 Guest memory: stage 2 through the pmap
NVMM already models guest RAM as a `vmspace`, and QEMU maps its buffers
into it with `NVMM_IOC_HVA_MAP` / `GPA_MAP`. Faults go through
`vm_fault()`. The arm64 work is a stage-2 pmap flavour, mirroring
`pmap_ept_transform` on x86:
- **`pmap_stage2_transform(pmap, flags)`:** marks the pmap STAGE2 and
  allocates a concatenated level-1 root for a 40-bit IPA. It doesn't use
  ASIDs; the VMID lives in the NVMM machine.
- **PTE encoding:**
  - S2AP (bits 7:6) instead of AP/nG/UXN;
  - MemAttr (bits 5:2) directly: Normal WB 0b1111 for RAM, Device-nGnRE
    0b0001;
  - XN (bit 54) from `VM_PROT_EXECUTE`.
  - Every stage-1-only path in `pmap.c` (`pmap_enter`, `pmap_remove`,
    `pmap_protect`, `pmap_clear_modify`, `pmap_ts_referenced`,
    `pmap_extract`) needs a STAGE2 branch.
  - Accessed and dirty tracking uses AF (bit 10) and DBM. The A72 has no
    hardware DBM, so dirty tracking goes through write-protect faults,
    the same as stage 1 today.
- **TLB invalidation:** a STAGE2 pmap can't use `TLBI VAE1IS`. Every
  change to a stage-2 mapping calls the backend's invalidation hook:
  `HYP_TLBI_VMID(vmid, ipa)` → `TLBI IPAS2E1IS` + `DSB ISH` + `TLBI
  VMALLE1IS`. Linux does the last step too, because stage-1 entries
  cached from stage-2 walks may be stale.
  - A generation counter (`pm_invgen`, like x86) lets `vcpu_run` skip
    flushing when nothing changed.
- **Cache maintenance** (no FEAT_FWB on ARMv8.0):
  - Before a page first becomes visible to a guest, clean it to PoC
    (`DC CVAC` range). The guest may run with stage-1 caches off (edk2 and
    early Linux), and would otherwise read stale RAM.
  - On the first executable mapping, invalidate the icache to PoU
    (`IC IALLUIS`, or by range).
  - KVM and FreeBSD vmm do the same.
- **Set/way cache ops:** trapped (HCR.TSW). Emulate them as clean and
  invalidate of the whole VM's memory, by VA through the host mapping, the
  way KVM does. edk2 uses them.
- **VMIDs:** 8 bits (VTCR.VS=0). Allocate per machine with a generation
  scheme, and flush all on rollover. With at most a handful of VMs
  rollover never happens in practice, but the code handles it.
- **vCPU migration between physical CPUs:** a host thread may move. If a
  vCPU runs on a different physical CPU from last time, invalidate that
  VMID's stage-1 entries locally before entering (Linux's
  `last_vcpu_ran`), because the guest's non-broadcast TLBIs only hit the
  old CPU.

### 3.4 Exits
EL1 decodes ESR_EL2.EC:

| EC | Cause | Handling |
|---|---|---|
| 0x24 | Data abort from lower EL, stage-2 fault (HPFAR = IPA) | RAM IPA: `os_vmspace_fault()` and retry (MI code). Else MMIO: with ISV=1, decode SAS/SRT/WnR/SSE/SF from ESR and return `NVMM_VCPU_EXIT_MEMORY` to userland. ISV=0 (ldp/stp to MMIO): exit with `INVALID`; Linux doesn't do that to MMIO. |
| 0x20 | Instruction abort, stage 2 | Fault in; executing from MMIO is invalid. |
| 0x01 | WFI/WFE | WFI: `NVMM_VCPU_EXIT_HALTED` unless an IRQ is pending. WFE: yield and retry. |
| 0x16 | HVC | SMCCC/PSCI: `NVMM_VCPU_EXIT_HVC` to QEMU, which already implements PSCI (`arm_handle_psci_call`) for hvf/kvm. Spectre `SMCCC_ARCH_WORKAROUND_*` queries answer NOT_SUPPORTED in the kernel. |
| 0x17 | SMC (trapped by TSC) | Same as HVC. |
| 0x18 | MSR/MRS trap (TACR, TIDCP, PMU, debug) | Emulate in the kernel: PMU absent, debug registers RAZ/WI, ACTLR RAZ/WI. Anything else goes to userland as `EXIT_SYSREG`. |
| IRQ vector | Host interrupt | `EXIT_IRQ`, handled in the kernel and loops. |
| 0x2f | SError | Inject a virtual SError (VSE), or kill the VM; log it. |

The **ioctl ABI** adds `sys/dev/virtual/nvmm/aarch64/nvmm_aarch64.h`:
- `struct nvmm_aarch64_state`: GPRs, PC, PSTATE, SP_EL0/EL1, the EL1
  sysreg set, FP/SIMD, and timer CVAL/CTL;
- exit reasons and `struct nvmm_vcpu_event` (IRQ, FIQ, SError);
- machine config for `NVMM_MACH_CONF_AARCH64_GIC` and the vtimer offset.

`nvmm.h` includes it under `__aarch64__`, as it does for x86.

### 3.5 Interrupts and timer, in two stages
**Stage A, simple (P3/P4).** Use QEMU's userland GICv2 (`-M
virt,gic-version=2`; the arm_gic device model):
- Guest accesses to the GICD and GICC MMIO regions trap as stage-2 data
  aborts → `EXIT_MEMORY` → QEMU's GIC model.
- QEMU raises the vCPU's IRQ line → `NVMM_IOC_VCPU_INJECT` → HCR_EL2.VI.
  The guest takes a virtual IRQ and reads GICC_IAR (MMIO, trapped).
- **Virtual timer:**
  - The guest owns CNTV (CNTVOFF per VM). The host can't receive PPI 27
    (16+11) for the guest while the guest isn't running.
  - On exit, EL1 checks the guest's CNTV_CTL ISTATUS and raises the
    timer PPI in QEMU's GIC, as hvf does: `hvf_sync_vtimer` + vtimer
    masking.
  - While the vCPU is halted in WFI, a host callout set for the guest's
    CVAL wakes the vCPU thread.

This is slow on interrupt-heavy work, since every IAR/EOI is an exit. It
is still far faster than TCG, and needs no in-kernel GIC.

**Stage B, fast (P5).** Hardware virtual CPU interface:
- Map GICV (0xff846000) into the guest at the virt machine's GICC address
  with Device stage-2 attributes. The guest's GICC accesses then go to
  hardware and never trap.
- Keep pending virtual interrupts in GICH_LR0–3, with an overflow queue
  in the kernel and the maintenance interrupt (PPI 9) to refill.
- Save and restore GICH_HCR/VMCR/APR/LRs on each switch.
- The distributor (GICD) stays emulated, either in the kernel (a small
  GICv2 distributor: about 600 lines, priority and target routing only)
  or in QEMU at first.
- The vtimer is injected in the kernel through a list register when the
  host takes PPI 27 while the guest runs, with CNTV masked until the
  guest EOIs.
- QEMU switches from `arm_gic` to a new `kvm-arm-gic`-like stub device
  (`nvmm-arm-gic`) that forwards irq lines into the kernel.

Measure Stage A first. If the Forgejo install target is met, Stage B can
wait.

**Stage B as built (2026-11-26, `nvmm_aarch64_vgic.c`).**
- **Distributor:** emulated in the kernel (GICD MMIO exits are handled in
  `aarch64_mmio_kernel` and never reach QEMU). SGIs are always enabled
  and edge-triggered.
- **List registers:**
  - Rebuilt at every entry (`vgic_flush`) and read back at exit
    (`vgic_sync`). Interrupts stay disabled from flush through sync, so a
    maintenance PPI cannot storm the host.
  - A per-pCPU shadow of LR/APR/VMCR skips redundant GICH writes.
  - A level IRQ whose line is still high gets LR_EOI, so a maintenance
    exit resamples it.
  - Overflow uses GICH_HCR.UIE.
- **vtimer:**
  - PPI 27 is a level line resampled at each entry. The physical PPI 27
    is masked while it is asserted.
  - WFI sleeps in the kernel (`vgic_wfi`): a systimer one-shot at CVAL,
    plus `tsleep` PCATCH. The sleep is capped at 10 ms and ends early
    when a writer waits on the machine lock (`lockmgr_exclpending`), so a
    QEMU memory-map change never waits behind a sleeping vCPU.
- **Kicks:** a `wakeup()` for a vCPU asleep in WFI, an IPI to its CPU when
  it is in the guest.
- **GICV mapping:** GICV's 8 KB is mapped into stage 2 as fictitious
  PAT_UNCACHED pages. `vgic_s2_fixup` remaps them after a fault.
- **MI change:** `mach_conf_shared` in `nvmm_impl` lets the IRQ op run
  under the machine *reader* lock. QEMU's device threads then raise lines
  without serialising against running vCPUs.
- **QEMU side:** the `nvmm-arm-gic` device (`target/arm/nvmm/nvmm-gic.c`)
  forwards lines (`MACH_CONF_IRQ`), hands over the GICD/GICC addresses at
  machine-init-done (`MACH_CONF_VGIC`), and resets (`MACH_CONF_RESET`).
  `virt.c` picks it when the kernel has the capability. Set
  `QEMU_NVMM_VGIC=0` to fall back to Stage A.

### 3.6 Userland
- **`lib/libnvmm`:**
  - `libnvmm_aarch64.c` (small): `nvmm_vcpu_getstate`/`setstate` for the
    aarch64 state, and MMIO assists.
  - With ISV=1 the access is fully described by ESR, so there's no
    instruction emulator. That's the largest x86 file, and we don't need
    it.
- **QEMU** (new patches `00xx-nvmm-aarch64-*` in `tools/ports/qemu-pi/patches`):
  - `meson.build`: allow nvmm for `aarch64-softmmu` on DragonFly, keeping
    x86 as before.
  - `accel/nvmm` (generic accel registration), shared with i386 where
    possible.
  - `target/arm/nvmm/nvmm.c`, modelled on `target/arm/hvf/hvf.c`:
    - vCPU init: MPIDR, `-cpu host` = cortex-a72 ID registers;
    - the run loop and exit dispatch (MMIO → `address_space_rw`, HVC →
      `arm_handle_psci_call`);
    - IRQ/FIQ lines → inject;
    - vtimer sync;
    - state get/set for the gdbstub and reset.
  - `hw/arm/virt.c`: allow `-accel nvmm` with `gic-version=2`.
- **FlyNAS** (`flynas-helper.c`, aarch64 branch):
  - If `/dev/nvmm` exists: `kldload nvmm`, `-accel nvmm -cpu host -M
    virt,gic-version=2`.
  - Otherwise: the current TCG argv.
  - `vmhost.lua` reports `accel = nvmm` and `emulated = false`; the UI
    label goes away.

### 3.7 In-kernel virtio-mmio devices (vhost-like, 2026-11-26)
`nvmm_aarch64_vio.c`; notes in `docs/hypervisor-vio-notes.md`.

- **What it does:**
  - The kernel emulates virtio-mmio v2 devices in the virt board's
    virtio-mmio slots (window 0x0a000000 + slot × 0x200, SPI 48 + slot).
  - Queue notifies and register accesses are handled inside the vCPU's
    data-abort exit. Interrupts go straight to the vGIC.
  - Neither the data path nor the doorbells pass through QEMU or its BQL.
- **net:**
  - Attaches to an open tap through `tap_kattach()`, a kernel-consumer
    hook in `if_tap.c`.
  - TX copies guest frames into mbufs and calls `if_input` in the vCPU
    thread.
  - RX runs in the tap's `if_start`, copying into the guest's rx buffers.
  - Features: MRG_RXBUF, CSUM, HOST_TSO4/6 (2026-11-27). A guest TSO
    frame (up to 64 KB) is cut into MSS segments in `vnet_tso()`: the
    headers are copied, the payload clusters shared by `m_copym()`, and
    the IP and TCP checksums computed per segment. The host stack has no
    software TSO for forwarded packets and genet has no TSO, so the
    segmentation can't be deferred. `debug.nvmm_vio.net_offload=0` turns
    it off for new devices. RX offloads (GUEST_CSUM/TSO) are not done.
  - FlyNAS app VMs use it since 2026-11-27: the helper passes
    `-object nvmm-vdev,dev=net` plus `-nic none` when `debug.nvmm_vio`
    exists. Without `-nic none`, QEMU adds its default user-mode NIC,
    which becomes eth0. The disk is an explicit `virtio-blk-pci` with
    bootindex=1; without a bootindex the firmware fell to the EFI shell
    once the QEMU NIC was gone. Seafile, 10 clients: 29 → 37 MB/s, guest
    softirq 24 → 20% of the VM, ksoftirqd 40 → 24% of a vCPU, about 33
    segments per TSO frame, 0 mismatches.
- **blk:**
  - Backed by a regular file, typically a raw image on hammer2-raid6.
  - 8 kthreads per disk call `VOP_READ`/`VOP_WRITE` directly on DMAP
    iovecs of the held guest pages, with no bounce copy.
  - They use a device-level sequential hint: the workers finish requests
    out of order, which defeats the file's own `f_nextoff` heuristic.
  - FLUSH performs fsync(2).
- **QEMU:**
  - `-object nvmm-vdev,dev=net,ifname=tapN,mac=..,slot=31`
  - `-object nvmm-vdev,dev=blk,file=..,serial=..,readonly=..,slot=30`
  - `nvmm-vdev` is in `qapi/qom.json`, as `-object` requires.
  - QEMU opens the backend and passes the fd with `MACH_CONF_VDEV`. The
    kernel keeps its own file reference.

### 3.8 Host directories in app VMs: virtio-fs (2026-11-27)
**Goal:** an app VM (Linux guest) mounts a host hammer2 directory
directly (`mount -t virtiofs TAG /mnt`). Today an app's data lives in its
qcow2 image, invisible to SMB/NFS, snapshots per share and the FlyNAS file
browser.

**Options weighed (evidence from the tree, 2026-11-27):**

- **(a) in-kernel virtio-fs in `nvmm_aarch64_vio.c`, FUSE served through
  the DragonFly VFS, no DAX.** Chosen.
  - Reuses everything §3.7 already has: virtio-mmio v2 transport, split
    rings with EVENT_IDX/INDIRECT, `vq_chain`/`vio_xfer`, worker kthreads,
    and the zero-copy path of vblk (`VOP_READ`/`VOP_WRITE` on DMAP iovecs
    of held guest pages). Only the request decoder is new.
  - No QEMU in the data path, no BQL, no extra process or memory sharing.
  - The FUSE ABI is in the tree (`sys/vfs/fuse/fuse_abi.h`, 7.28): the
    structs, opcodes and flags, including `max_pages`.
  - Risk: a bug is a host panic, not a crashed daemon, and the guest
    reaches VFS code paths directly. Mitigated by the narrow op set and
    the confinement rules below.
- **(b) userland virtiofsd over vhost-user.** Not possible here without
  porting work bigger than (a):
  - vhost-user needs the guest RAM shared with the daemon
    (memory-backend-memfd/file, `share=on`). `nvmm_hva_map()` (nvmm.c)
    replaces QEMU's mapping of guest RAM with its own anonymous VM object
    (`os_vmobj_create` + a fixed `os_vmobj_map` over the hva), so a
    file-backed share would be silently dropped.
  - Our QEMU build has `CONFIG_VHOST*`, `CONFIG_EVENTFD` and
    `CONFIG_MEMFD` undefined: meson disables `have_vhost_user` when
    `host_os != 'linux'` and libvhost-user is a Linux-only subproject;
    `event_notifier-posix.c` says a pipe-emulated eventfd "won't do".
  - virtiofsd (Rust) is Linux-only (`/proc/self/fd`, `openat2`,
    `O_PATH`, `renameat2`, Linux capabilities). Every request would also
    cross two context switches (vCPU exit -> QEMU -> daemon).
- **(c) QEMU's virtio-9p.** The fallback, not needed:
  - qemu-9.2.4 `meson.build:2320` only builds virtfs for
    `host_os == 'linux' or host_os == 'darwin'`; our configure prints
    "VirtFS (9P) support: NO". It would need a DragonFly backend port
    (xattr, `*at` semantics), runs in QEMU's main loop under the BQL, and
    9p is known slow (one msize-bounded request in flight per fid, no
    page-cache coherence model).

**Guest side.** Alpine 3.24 (`linux-virt` 6.18.60) ships `fuse.ko` and
`virtiofs.ko`. The Linux virtio-fs driver: device ID 26, config
`{tag[36], le32 num_request_queues}`, queue 0 = hiprio (FORGET,
BATCH_FORGET, INTERRUPT: no reply), queues 1.. = requests. It mounts with
`default_permissions` and `allow_other`, so the guest checks permissions
itself and never sends ACCESS. `max_pages` is bounded by the ring size
(256 here, minus header descriptors).

**FUSE ops** (`vfs_op()`):

| op | host |
|---|---|
| INIT | 7.28 max; ASYNC_READ, ATOMIC_O_TRUNC, BIG_WRITES, AUTO_INVAL_DATA, PARALLEL_DIROPS, MAX_PAGES (128 pages = 512 KB), CACHE_SYMLINKS; WRITEBACK_CACHE with `debug.nvmm_vio.fs_wbcache=1`. Resets the session. |
| LOOKUP, GETATTR, SETATTR, READLINK, STATFS | `nlookup` + `cache_vget`, `VOP_GETATTR/SETATTR/READLINK`, `VFS_STATFS` |
| MKDIR, MKNOD, CREATE, SYMLINK, LINK | `VOP_NMKDIR/NCREATE/NMKNOD/NLINK`, `vn_open(O_CREAT|O_NOFOLLOW)`, `kern_symlink`; then chown to the request's uid/gid |
| UNLINK, RMDIR, RENAME, RENAME2 | `kern_unlink/kern_rmdir/kern_rename`; RENAME_NOREPLACE emulated (pre-lookup), EXCHANGE/WHITEOUT EINVAL |
| OPEN, RELEASE, READ, WRITE, FLUSH, FSYNC | a `struct file` per handle (`falloc` + `VOP_OPEN`); READ/WRITE go zero-copy through `vio_rw()` like vblk, with a per-handle sequential hint |
| OPENDIR, READDIR, RELEASEDIR, FSYNCDIR | `VOP_READDIR` with cookies -> `fuse_dirent`; no handle (fh 0) |
| FORGET, BATCH_FORGET, INTERRUPT, DESTROY | drop lookup counts; INTERRUPT ignored (requests are not interruptible) |
| others (xattrs, ACCESS, LSEEK, FALLOCATE, COPY_FILE_RANGE, locks, READDIRPLUS, SYNCFS, SETUPMAPPING) | ENOSYS: the guest remembers and falls back (local locks, generic lseek) |

**Node ids.** A node = a referenced vnode plus one namecache handle where
it was found (the parent for lookups below it). Hashed by id and by vnode
pointer, so hard links and repeated lookups of one file get one node id.
Ids are a 64-bit counter never reused within a device's life, so a stale
id from the guest finds nothing (ESTALE) rather than another file. A node
lives while the guest's lookup count (LOOKUP/CREATE/MKDIR/LINK/SYMLINK
minus FORGET) or a request in progress holds it; root (id 1) is
permanent. INIT and device reset drop the whole session. Cost: one vnode
reference per inode the guest caches; Linux FORGETs under memory
pressure, but a guest with a huge dentry cache pins as many host vnodes.
If that ever matters, keep only the namecache handle and get the vnode
through `VFS_VPTOFH`/`VFS_FHTOVP`.

**Security: confinement.** The server runs with the credential of the
opener of the directory (QEMU = root on FlyNAS) and does no permission
checks of its own: the guest's root is root on the share, as with
virtiofsd's default. What it guarantees is that nothing outside the
share is reachable:

- Every name is one component: NUL-terminated inside the request, 1..255
  bytes, no `/`, not `.` or `..`.
- Lookups start at the parent node's namecache handle with
  `nlookup_init_root()`, whose root and jail are the share, and without
  `NLC_FOLLOW`: a symlink is never followed on the host (the guest gets
  the link and resolves it in its own namespace). CREATE adds
  `O_NOFOLLOW`. Even a followed link would stop at the share root.
- Node ids and file handles are hash keys, never pointers.
- No device nodes (MKNOD of CHR/BLK = EPERM); set-id bits are cleared on
  non-directories at create and chmod.
- Mount points below the share are crossed, as nullfs would.

**uid/gid.** Identity mapping: guest uid/gid = host uid/gid, new objects
are chowned to the request's uid/gid. FlyNAS shares are owned by NAS
users (1001+) while container apps run as their own uids, so the recipe has to set the app's user to the share owner, or
the share gets an ACL-like group. A per-device uid/gid squash (all guest
ids -> one host uid) is a small addition if needed.

**Concurrency.** `debug.nvmm_vio.fs_queues` request queues (1..4, the
guest uses one per vCPU up to that) plus the hiprio queue;
`fs_workers` kthreads per request queue (default 8) pop requests, so
one slow fsync or a cold read does not stall a `stat`. The node and
handle tables have one lock, held only for the hash operations; the VFS
does its own locking.

**QEMU and FlyNAS.** `-object nvmm-vdev,id=f0,dev=fs,file=DIR,tag=TAG,slot=29`
(QEMU opens DIR `O_RDONLY|O_DIRECTORY`, the tag travels in the conf's
serial field, 20 bytes max). flynas-helper vmstart would take an extra
`share=` argument naming a dataset path it validates (under `/data`, a
real directory, no symlinks), add the object when `debug.nvmm_vio`
exists, and the recipe adds `TAG /data virtiofs defaults 0 0` to the
guest's fstab.

**Performance expectations.** Same data path as vblk (§3.7: 80–95 MB/s
seq write, 200–320 MB/s read on the Pi), plus per-request FUSE overhead
(header copy and a vnode lookup). Two caches remain: the guest page cache
and the host buffer cache hold the same data (DAX would map the host's
pages into stage 2 instead, a later project). Metadata-heavy work costs
a request per op where a guest file system on vblk would hit its own
cache.

**Effort.** The prototype (kernel ~1100 lines, QEMU ~25) fits a day.
FlyNAS integration (helper argument + validation, recipe fstab, UI
choice of share) about a day; xattrs (Docker overlay on the share is
not a goal), READDIRPLUS, uid squash and DAX are follow-ups.

**EFI boot (fixed 2026-11-27).** With the fs device present the guest's
UEFI firmware (`edk2-aarch64-code.fd`, ArmVirtQemu) used to hang before
grub handed over to Linux. QMP `info registers` and a frame-pointer walk
put the vCPU in a delay-and-poll loop under VirtioFsDxe (firmware offsets
0x6ea08/0x70868/0x746c4). Cause: edk2's VirtioFsDxe never calls
SetQueueNum, so its virtio-mmio v2 `SetQueueAddress` writes QUEUE_NUM 0
before QUEUE_READY, for a ring it built QUEUE_NUM_MAX long. `vq_enable`
rejected num 0 and left the queue dead, and the firmware polled the used
ring forever. QEMU's own devices accept it (`virtio_queue_set_num`
ignores 0 and vring.num keeps its default). `vq_enable` now takes num 0
as num_max. VirtioBlkDxe and VirtioNetDxe call SetQueueNum, which is why
vblk and vnet never hit it. Verified on the Pi: EFI boot with the fs
device in 24 s, and the functional checks pass.

## 4. Phases and exit tests

Each phase is developed and tested on QEMU `virt,virtualization=on`
(nested TCG, `bin/arm-vm`) first, then on the Pi.

| Phase | Work | Exit test |
|---|---|---|
| **P0 prerequisites** | gtimer: if every CPU booted at EL2, use the EL1 physical timer (CNTP, PPI 14) for the host. Else keep CNTV and disable NVMM. Record per-CPU boot EL. `hw.nvmm` capability probe: boot EL, PARange, VMID bits, GICH present in FDT + GICH_VTR list-register count. | Kernel boots on the Pi and `virt` with the host on CNTP; `sleeplat` and callout tests unchanged; the RAID6 suite passes; x86 untouched. |
| **P1 EL2 runtime** | EL2 page tables, hyp vectors loaded via the stub on all CPUs, `HYP_RUN` world switch, a test ioctl that runs a 10-instruction guest blob (identity stage 2, MMU off) ending in HVC. Module load and unload reinstall the stub. | `nvmmtest hello` returns the HVC immediate and the guest's register values on every CPU; 10⁶ enter/exit round trips (cost per exit, target < 2 µs); 1000 load/unload cycles. |
| **P2 stage 2** | `pmap_stage2_transform`, STAGE2 PTEs, invalidation through HYP_TLBI, cache clean on first map, VMID allocator, migration flush. NVMM MI memory ioctls hooked up. | Guest blob with stage-1 MMU on touches 1 GB of guest RAM; host sees the pattern; host remaps and unmaps under the guest (munmap, fork, swap pressure) with no stale reads; `vm_fault` paths under `INVARIANTS`. |
| **P3 exits and IRQs** | Exit decoding table §3.4, PMU/debug/set-way/ACTLR emulation, VI injection, vtimer handling, WFI halt and wakeup, `libnvmm_aarch64`. | Bare-metal test guest (a few hundred lines, in `tools/nvmm-test/`): MMIO round trip, PSCI exit, WFI + timer wakeup at 1 kHz for 60 s with no drift, set/way loop. |
| **P4 QEMU accel** | `target/arm/nvmm`, meson, virt glue, Stage-A GIC. | edk2 → Alpine aarch64 boots to ssh on `-accel nvmm -smp 1..4`; 20 boots each, no hangs; `docs/qemu.md` T3–T7 rerun with NVMM, recording the speedup over TCG. |
| **P5 vGIC (if needed)** | §3.5 Stage B. | Same as P4, with interrupt-heavy work (network T6, disk T5) improving; LR overflow tested with 64 IRQ sources. |
| **P6 FlyNAS** | Helper/argv, `vmhost.lua`, UI label, install.sh `kldload` at boot (`nvmm_load` only on aarch64 with EL2). | `test-pi-vms.mjs`: Forgejo install → first 200 under 5 min; stop/start/delete; x86 `run-all.sh` 7/7. |
| **P7 soak** | 12 h with 2 app VMs, kill -9 QEMU during heavy I/O, host memory pressure, 500 VM create/destroy cycles. | No host panic or hang, no guest corruption (sha256 of data written in guests). |

Effort: P0 2–3 days, P1 1 week, P2 1–2 weeks, P3 1 week, P4 1 week, P5
1–2 weeks, P6 2–3 days, P7 ongoing. That is about 6–8 weeks of focused
work. P2 and P1 carry most of the risk.

## 5. Risks

| Risk | Effect | Mitigation |
|---|---|---|
| EL2 exception or hang | Pi freezes with no DDB (DDB runs at EL1). The watchdog, if armed, reboots into the same kernel. | Develop on `virt` first. Keep a minimal EL2 panic path that writes ESR_EL2/ELR_EL2/FAR_EL2 to the PL011 directly. Never autoload nvmm on the Pi until P7. `kernel8-good.img` fallback. Serial capture always on (`startserial.sh`). |
| Secondary CPUs entered at EL1 (armstub variant) | No hypervisor on those CPUs | P0 checks; NVMM refuses to attach if any CPU lacks EL2. |
| Stale TLB or cache after stage-2 changes | Silent guest memory corruption | Invalidate conservatively (VMALLE1IS too), clean to PoC on first map, P2 and P7 corruption tests with sha256. |
| Host timer move to CNTP breaks timekeeping | Host clock problems | P0 runs `sleeplat`, `kern.timecounter` checks and the RAID6 suite before anything else builds on it. |
| A72 errata (1319367 and others) | Rare TLB corruption | Follow Linux's workaround sequences; list the r0p3 errata in P1. |
| GICv2 virtualization quirks on the GIC-400 (LR count, maintenance IRQ routing on the BCM2711) | Lost or duplicated guest IRQs | Stage A avoids the vGIC entirely; Stage B only after A works. |
| QEMU arm accel assumptions (it expects KVM or HVF) | QEMU build or run problems | Model closely on `hvf.c`, which has the same userland-GIC structure. |
| VM memory pinned or wired by the pmap | Host memory pressure | Stage-2 pages are normal pageable VM pages through `vm_fault`, like x86 NVMM. Test under memory pressure in P2. |

## 6. Rules for agents (same machinery as docs/qemu.md §6–7)

- **Locks:** `tools/locks/{host-build,pi,h2dev}.lock` as in qemu.md §7.
  `bin/arm-qemu` and `bin/arm-kbuild` take the host lock themselves where
  noted; don't wrap them twice.
- **Kernels:** only the coordinator builds and deploys kernels to the Pi,
  loads `nvmm.ko` on the Pi for the first time in each phase, and
  reboots it.
  - Agents develop on `bin/arm-vm` (virt, virtualization=on) and hand over
    a tested module or kernel patch.
- **First Pi load of each new EL2 build:** with serial capture running,
  the watchdog armed, and a known-good kernel ready.
- **x86:** any MI NVMM or `pmap.h` change is built and boot-tested on
  h2dev (`bin/arm-x86build`). FlyNAS x86 VMs (q35/NVMM) must still pass
  `run-all.sh`.
- **Shared code:** FreeBSD's `sys/arm64/vmm` and Linux's `arch/arm64/kvm`
  are references for hardware facts only: register sequences, errata,
  GIC LR formats. Locking, SMP, VM and driver structure follow DragonFly
  and NVMM idioms (memory: dfly-values-over-fbsd).

## 7. Progress

### P0 (fork `2766164ebd`, 2026-11-24)
- **Timer.** The host runs on CNTP (INTID 30) when entered at EL2.
  `hw.gtimer.phys=0` forces the virtual timer.
- **Capability probe.** `machdep.hyp.{el2,boot_el,pa_bits,vmid_bits,gic}`.
- **Results.**
  - Pi: `boot_el: 2 2 2 2`, GICH/GICV with 4 LRs.
  - Timing: sleeplat ppoll 1.005 ms, wakelat 8.6 µs.
  - FlyNAS health 200.
  - RAID6 suite on the Pi: 643/0 full plus 55/0 O+R, matching the #63
    baseline.
  - Promoted to `kernel8-good.img` 2026-11-24. The old #63 is kept as
    `kernel8-good-63.img`.

### P1 EL2 runtime (fork `6c487d3632`, 2026-11-24)
- **Files.** `sys/dev/virtual/nvmm/aarch64/`:
  - `nvmm_aarch64_hypasm.S`: three vector tables (init with MMU off,
    host hypercalls, guest exits) and the world switch.
  - `nvmm_aarch64_hyp.c`: install/uninstall, EL2 identity map, the
    self-test.
  - `nvmm_aarch64_hyp.h`: context layout shared by the C and assembly.
  - `nvmm_aarch64.c`: an `nvmm_impl` whose ident requires every CPU at
    EL2 and the host on CNTP; machines and vCPUs come in P2.
  - `nvmm_aarch64.h`: ABI draft.
  - MI hooks in `nvmm.h`, `nvmm.c`, `nvmm_internal.h` and `nvmm_os.h`
    (`machine/segments.h` is x86 only), plus `Makefile`. Built as a
    module only (`MODULES_OVERRIDE=dev/virtual/nvmm`).
- **Hypercalls.** `HYP_FN_PING`, `HYP_FN_RUN(ctx_pa)`,
  `HYP_FN_RESET(stub_pa)` and `HYP_FN_TLBI_VMID(vttbr)`, numbered
  `0x4e56000x`. `HYP_FN_INIT` goes through the init vectors.
- **World switch state.**
  - Host: x18–x30, ELR/SPSR_EL2, 24 EL1 system registers, MDCR_EL2.
  - Guest: all GPRs, the same EL1 set, CNTV_CTL/CVAL, CNTVOFF, HCR,
    VTTBR, VPIDR/VMPIDR, ESR/FAR/HPFAR on exit.
  - Guest FP/SIMD traps (CPTR_EL2.TFP) until P2 adds lazy switching.
  - CNTP traps for the guest (CNTHCTL EL1PCEN=0).
  - `TLBI VMALLS12E1` on every entry (no VMID generations yet).
  - EL2's own exceptions are recorded in the per-CPU area
    (`fault_esr/elr/far`) and the CPU parks.
  - EL2's identity map is execute-never except the runtime's pages, so
    a mispredicted branch can't speculate into kernel text (A72 erratum
    1319367 is about speculative AT).
- **Test.**
  - `sysctl debug.nvmm_hyp.test=N` runs a 6-instruction guest at IPA 0
    (MMU off) on every CPU. The first exit must be EC 0x16, imm 0x42,
    x0=0x1234, x1=0x1235, pc=0xc. Then N timed HVC round trips, and the
    guest's own count must match.
  - `debug.nvmm_hyp.cycle=N` uninstalls and reinstalls N times, testing
    after each.
- **virt (TCG, `virtualization=on`).**
  - `-s 2` and `-s 4`: install on all CPUs, test PASS (2000 round trips
    per CPU), 20 cycles PASS, kldunload, kldload, test PASS, unload.
  - EL1 boot: MOD_LOAD returns ENOTSUP, test sysctl returns ENXIO.
  - TCG timings are meaningless (~0.1 ms per exit).
- **Pi (4 × A72 at 1.2 GHz, P0 kernel).** First load worked; nothing
  showed on the serial console.
  - 10⁶ HVC round trips per CPU: **2.05–2.08 µs per exit**, with about
    300 IRQ exits per CPU along the way.
  - 1000 uninstall/install cycles PASS (0.18 s in all). Unload, reload,
    test (10⁵) PASS, unload. FlyNAS health 200 afterwards.
  - The per-entry `TLBI VMALLS12E1` costs 0.37 µs. A throwaway build
    without it ran at **1.69 µs per exit**. So the < 2 µs target needs
    VMID tracking: flush only when a VMID is reused, or when a vCPU
    moves to a CPU where its VMID has stale entries. That is P2 work.
  - Still on the table: the 24 EL1 system registers saved and restored
    each way. Most guest exits only need ESR, FAR and HPFAR, so lazy
    sysreg switching (as KVM does) is an option if exits turn out to
    dominate.

### P2 stage 2, machines and vCPUs (fork `7e3db069c5`, `01f87cd53f`, 2026-11-25)
- **Stage-2 pmap** (`pmap.c`, `pmap.h`). `PMAP_STAGE2` makes a
  vmspace's pmap the guest's IPA space, so x86 NVMM's memory model carries
  over: guest RAM is ordinary pageable VM, and the MI loop faults it in
  with `vm_fault()`.
  - 39-bit IPA, walk from L1 (VTCR SL0=1). The root is an L1 table hung
    under `L0[0]` of the normal pmap tree.
  - S2AP (bit 7 = write, the opposite sense to stage 1's AP), MemAttr WB
    or device, XN.
  - Software DBM as for stage 1. `pte_writable()`, `pte_mkro()` and
    friends take the pmap.
  - TLB maintenance goes through a hook, `pm_s2inval`, which issues
    `HYP_FN_TLBI_IPA` (broadcast `IPAS2E1IS` per page plus `VMALLE1IS`;
    above 64 pages, `VMALLS12E1IS`).
  - Every stage-2 enter of a WB page cleans it to PoC and syncs the
    icache, since the guest may run with caches off.
  - `pmap_stage2_fault()` resolves access-flag faults and clean-page
    write faults in place.
- **TLB rules** (§3.3).
  - VMID = machid + 1 (NVMM allows 128 machines). The P1 self-test uses
    VMID 255. Destroy flushes the VMID everywhere.
  - Guest HCR has FB | BSU_IS, so guest TLBI and IC broadcast.
  - The per-entry `VMALLS12E1` is gone. Instead, the entry does a local
    `TLBI VMALLE1; IC IALLU` (hc.flush) only when another vCPU of the
    same machine ran last on this CPU.
  - SCTLR/TCR are switched with EPD0/EPD1 set first, for erratum 1319367
    (all A72 revisions).
- **vCPUs.** One contiguous page per vCPU holds the hypctx and the guest
  FP. State goes through the comm page (GPRS, SYSREGS, FPU, TIMER, INTR).
  - FP traps (CPTR_EL2.TFP) until the guest first uses it. After that,
    FP is switched eagerly around each entry, with the thread's own FP
    parked in its pcb.
  - Exits:
    - Stage-2 abort: fixed in place, or EXIT_MEMORY (the MI loop faults
      RAM in; MMIO goes to userland with the ESR syndrome).
    - HVC: exit, pc already past it.
    - SMC: pc += 4, exit.
    - WFI: HALTED. WFE: re-enter.
    - Sysreg trap: exit, pc at the instruction.
    - Host IRQ: re-enter unless `os_return_needed()`.
    - Anything else: INVALID with ESR/FAR/HPFAR.
  - A livelock detector reports any non-IRQ exit that repeats 200000
    times in a row (stage-2 descriptors included) and returns INVALID.
  - `NVMM_MAX_RAM` is 512 GB on aarch64.
- **HPFAR on real hardware.** For a stage-2 *permission* fault that was
  not on a stage-1 walk, HPFAR_EL2 is UNKNOWN. QEMU fills it in; the A72
  leaves 0.
  - Symptom: the first Pi run spun forever on DBM write faults against
    IPA 0.
  - Fix: the EL2 exit translates FAR with `AT S1E1R` while the guest's
    stage 1 is still live (as KVM does). If the walk fails, HPFAR = ~0
    and the guest retries.
- **Test: `tools/nvmm-test/s2test`** (raw ioctls, static; built by
  `build.sh`). The guest runs with its stage-1 MMU on (identity map, 1 GB
  blocks, VBAR full of `hvc #0xee`). It checks:
  - The guest writes then reads one word per page of all RAM; the host
    checks it, and the reverse.
  - A dense 64-byte-stride pass.
  - FP: first-use trap, guest result, host FP intact.
  - WFI → HALTED.
  - MMIO load: exit syndrome, emulation, step.
  - GPA remap under the guest: the guest sees the new page at once.
  - Unmap gives MMIO; remap back works.
  - Two vCPUs with the same VMID and ASID but different stage-1 tables
    for one VA (the hc.flush rule).
  - Two machines with the same GPA and different memory (VMIDs).
  - fork() with the child writing guest RAM (VM_INHERIT_SHARE).
  - 20 create/destroy cycles.
- **virt.** P1 test PASS, s2test 22/0 (128 MB).
- **Pi (kernel #2 = P2 pmap, at 1.2 GHz).**
  - s2test 22/0 on 3 runs with 1 GB.
  - Faulting in 260096 guest pages takes 3.36 s (**12.9 µs per page**:
    vm_fault, zero-fill, clean to PoC).
  - Userland HVC round trip **4.7 µs** (VCPU_RUN plus a GETSTATE ioctl
    each).
  - In-kernel exits (P1 test) **2.03 µs**. The 0.34 µs over the 1.69 µs
    no-TLBI experiment is the erratum 1319367 SCTLR/TCR sequence (two
    extra ISBs each way).
  - P1 test 100k per CPU PASS, 200 install cycles PASS. Killing a
    process inside VCPU_RUN works, and unload follows.
- **Swap pressure (2026-11-25).** `s2test -H HOGMB` forks a hog that
  touches HOGMB of anonymous memory between a guest write pass and a
  guest check pass, three rounds. The Pi has 4 GB of swap on
  `/vm/swapfile` (vn0, attached by hand, not at boot).
  - `-m 3072 -H 4096`: **12/0**. Each round pages most of the guest out
    and back in: hog 31–43 s, guest check 16–17 s, no stale or lost
    words.
  - `-m 4096 -H 4096` and `-m 6144 -H 4096` lose the hog to the OOM
    killer in later rounds (status 9), but the guest check still passes
    every round. That overcommit is the test's sizing, not a stage-2
    bug.
- **INVARIANTS.** Both `ARM64_VIRT` and `ARM64_RPI4_R6` already build
  with INVARIANTS, so every P2/P3 run above was an INVARIANTS run.
- **Not done.** Lazy EL1 sysreg switching and skipping the host ESR/FAR
  restore are still open for exit cost.

### P3 exits, timer and libnvmm (2026-11-25)
- **ABI** (`nvmm_aarch64.h`, NVMM_KERN_VERSION 3).
  - `nvmm_cap_md.cntfrq`: the counter frequency.
  - `exitstate.cntvct`: the guest's virtual count at the exit.
  - `exitstate.cntv_ctl` and `exitstate.vtimer_masked` on every exit.
  - Events: EXCP (synchronous exception to the guest's EL1; UNDEF is
    esr 0x2000000) and INTR (HCR_EL2.VI).
- **Kernel exits.**
  - PMU and debug registers trap (MDCR_EL2 0xe60).
  - CNTP_* trap (CNTHCTL: EL1PCTEN only).
  - DC set/way is emulated in the kernel: a walk of the stage-2 tables
    cleans and invalidates the guest's mapped RAM to PoC, once per run of
    consecutive set/way ops.
  - ACTLR_EL1 (TACR) reads as 0 and ignores writes, in the kernel.
  - All other sysreg traps go to userland as EXIT_SYSREG, with pc still
    at the instruction.
  - The livelock counter resets on every exit that reaches userland. A
    guest polling a device register repeats the same MMIO exit
    legitimately; the counter is only for exits the kernel retries
    itself.
  - A kick (signal) is checked before every entry, so a SIG_IPI that
    lands between two runs is not lost.
- **Virtual timer contract** (Stage A; the same as Hypervisor.framework).
  - The guest's CNTV runs on the hardware. Its PPI 27 is unmasked at the
    host GIC while the vCPU runs.
  - When it fires: EXIT_VTIMER, and the kernel masks the PPI
    (`vtimer_masked`). Userland raises the line in its interrupt
    controller.
  - On every exit while masked, userland sets the line to
    `(cntv_ctl & 7) == 5`.
  - The kernel unmasks at entry once the timer no longer asserts.
  - **Bug found on virt:** the line was lowered at an exit where CVAL was
    still in the future, then the count passed CVAL before the next
    entry. Masked, the timer could not interrupt, and the guest waited
    forever (it stalled after 1000 ticks under nested TCG). Now an entry
    that finds the timer asserted while the last exit showed it quiet
    exits with VTIMER instead. QEMU's WFI wait is bounded by CVAL even
    while masked, for the same reason.
- **libnvmm** (`lib/libnvmm/libnvmm_aarch64.c`).
  - `nvmm_assist_mem()`: ISV syndromes, every size, sign extension,
    xzr. No decoder: ISV=0 accesses fail with ENODEV.
  - `nvmm_gva_to_gpa()`: 4 KB granule, TTBR0/TTBR1, blocks, AP/PXN/EL0.
  - `nvmm_vcpu_dump()`.
  - Built for aarch64 by `lib/Makefile` and `include/Makefile`.
- **Tests.** `tools/nvmm-test/libtest` checks every load/store form
  through the assist and the walker. `s2test` adds:
  - sysregs: PMU/debug/CNTP exits, UNDEF injection.
  - set/way loop.
  - the timer at 1 kHz, spinning and in WFI (EXIT_HALTED, the host
    sleeps until CVAL).
  - `-3` runs only these; `-T SECS` sets the timer length.
- **virt (nested TCG):** libtest 21/0, `s2test -3 -T 4` 10/0, 4000
  ticks with under 1 ms drift.
- **Pi (P3 module on kernel #2):**
  - libtest 21/0. Full s2test 32/0 (1 GB): set/way pass 116 ms.
  - `s2test -3 -T 60`: **60000 ticks in 59.9997 s (−0.30 ms), worst
    handling latency 29 µs**, 60000 HALTED exits. The §4 exit test
    passes.

### P4 QEMU accelerator (2026-11-25)
- **Code.** `target/arm/nvmm/nvmm.c` (~1000 lines, modelled on
  `target/arm/hvf/hvf.c`), meson and virt glue: QEMU patch
  `tools/ports/qemu-pi/patches/0020-nvmm-aarch64.patch`. Edit the tree in
  `build/qemu-9.2.4`, then `sh tools/ports/qemu-pi/mkpatch-nvmm.sh`
  regenerates the patch. For a quick test, `ninja -j2
  qemu-system-aarch64` in `build/qemu-obj` takes seconds; copy the
  stripped binary to the Pi and run it with `-L /usr/local/share/qemu`.
- **Use:** `-M virt,gic-version=2 -accel nvmm -cpu cortex-a72`.
  `vm.sh` takes `ACCEL=nvmm`.
- **Exit counters.** `debug.nvmm_exits.*` (module sysctls; writable, so
  they can be zeroed): one per exit cause, `user` for exits that reach
  QEMU, `mem_rep` for an MMIO exit at the same gpa and pc as the last
  one, and `last_gpa`/`last_pc`/`last_esr`. A stuck guest shows up as
  `mem_rep` climbing; `last_pc` plus QMP `info registers` (which also
  kicks the vCPU) finds the instruction.
- **Four QEMU bugs; the first three are "env and the kernel disagree":**
  1. **Replayed MMIO after a device sync (Linux boot 19 s → 1 s).**
     virtio-pci's `device_status` write calls `cpu_synchronize_state()`
     from inside the MMIO callback. That copied the registers into env
     *before* `nvmm_assist_mem()` advanced PC, and marked env dirty. The
     next entry wrote the old PC back and the guest repeated the store.
     Fix: after the assist, if the callback made env dirty, read the
     registers again.
  2. **edk2 hang on pflash (ROMD).** A flash command takes the pflash
     region out of ROMD mode, so its reads must trap. QEMU's listener
     skipped the `region_del` for a non-RAM, non-ROMD section, so the
     stage-2 mapping stayed and edk2 polled the status register forever
     (12 M exits, `last_gpa` 0x04000000). Fix: unmap on `region_del` for
     any `rom_device`, quietly when it is already unmapped.
  3. **Secondary CPUs never came up (smp > 1).** `post_reset` pushes the
     registers into the kernel and clears dirty. A powered-off vCPU then
     waits in the thread's idle loop and never enters
     `nvmm_vcpu_exec()`. PSCI CPU_ON rewrites env from the work queue,
     but nothing marked it dirty. The vCPU started from the kernel's
     stale state at PC 0 and looped in the vector table (PC 0x200).
     Fix: the thread loop sets `was_halted` whenever the CPU is halted,
     so the first exec after CPU_ON flushes env.
  4. **Guest timers slept a host tick (usleep 1000 took 14.5 ms).** The
     WFI wait used `qemu_cond_timedwait()`, whose timeout the host rounds
     up to its tick (hz 100). It is now `ppoll()` with an exact timeout,
     with SIG_IPI blocked across the `exit_request` check and unblocked
     only inside `ppoll`. Every kick sets `exit_request` before it signals,
     so no wakeup is lost. In-guest `usleep 1000` now costs ~1 ms.
- **T3 boot loop:** 20 boots each at smp 1, 2 and 4 (1 GB), 60/60 to
  ssh, 35–53 s each (the first boot runs cloud-init), no oops/segfault
  lines in any guest dmesg (`results/p4-loop-smp{1,2,4}.log`).
- **Boot.** Alpine aarch64 cloud image, edk2, kept disk, cloud-init off:
  **50 s** to ssh at smp 1 and at smp 4 / 2 GB (TCG: ~200 s at smp 4,
  322 s at smp 1). Netboot kernel to an initramfs shell: 1.0 s.
- **T4, CPU** (smp 1, 1 GB; native = the Pi host):

  | | NVMM guest | native | TCG guest |
  |---|---|---|---|
  | `xz -6 -T1` | 11.32 s | 9.9 s | 105.4 s (smp 4) |
  | `gzip -6` | 1.49 s | 1.2 s | 16.55 s (smp 4) |
  | `bzip2 -9` | 6.20 s | 5.8 s | |
  | `xz -d` | 0.28 s | 0.32 s | |
  | openssl sha256, 16 KB | 108 MB/s | 83 MB/s | |
  | 7z b, mmt1 | 1232 MIPS | | 139 MIPS |
  | `apk add` (6 pkgs, slirp) | 4 s | | 200 s |

  The guest is within 5–20% of native (sha256 is faster in the guest:
  its OpenSSL uses the ARMv8 crypto extensions). SMP scales: 4 parallel
  `gzip -6` of 64 MB take 12 s against 10 s for one.
- **Exit profile** (CPU-bound guest, 1 kHz tick): ~4000 exits/s reach
  QEMU. Each tick is one VTIMER exit plus about three GICv2 CPU-interface
  accesses (IAR at 0x0801000C, EOIR at 0x08010010). Stage B (P5) would
  remove the GICC exits; see the P5 decision below.
- **T5, disk** (smp 4 / 2 GB, `cache=none,aio=threads` on UFS `/vm`,
  fio as in `docs/qemu.md` T5; `pi/t5-run.sh`, `results/p4-t5.log`):

  | | raw NVMM | raw TCG | qcow2 NVMM | qcow2 TCG |
  |---|---|---|---|---|
  | seq write 1M qd4 | 113 MB/s | 113 | 130 | 121 |
  | seq read 1M qd4 | 66 MB/s | 79 | 65 | 78 |
  | 4k randread qd16 | **3854 IOPS** | 397 | **3520** | 340 |
  | 4k randwrite qd16 | **2454 IOPS** | 343 | **2338** | 321 |
  | `dd` 1 GB write, fsync | 110 MB/s | 40.8 | 133 | 39.5 |

  Sequential throughput is the USB disk's; random I/O is ~10× TCG.
  Integrity: 1 GB of urandom matched in the guest on both disks and on
  the host for raw after poweroff; `qemu-img check` is clean.
- **T6, network** (tap host-only and slirp, MTU 1500, 40 MB per run,
  `pi/k69-rerun.sh`, `results/p4-t6.log` and `p4-t6-ppoll.log`):

  | | NVMM | TCG (#63/#68) |
  |---|---|---|
  | tap guest→host | 19–23 MB/s | 4.5–5.4 |
  | tap host→guest | 15–22 MB/s | 1.7–3.2 |
  | slirp guest→host | 14–16 MB/s | 3.1–3.8 |
  | slirp host→guest | 21–23 MB/s | 3.9–4.1 |
  | ping host→guest over tap (avg) | 0.5–1.1 ms | 3.3 ms |
  | in-guest `usleep 1000` | ~1 ms (after fix 4) | ~6.7 ms |
- **T7, containers** (fresh guest smp 4 / 2 GB, slirp forwards;
  `pi/t7-run.sh`, `results/p4-t7.log`). Times from the start of the
  in-guest script:

  | step | NVMM | TCG |
  |---|---|---|
  | guest boot to ssh (fresh, cloud-init) | 52 s | 381 s |
  | `apk add docker …` done | 19 s | 183 s |
  | dockerd up | 23 s | 252 s |
  | forgejo:11 pulled (256 MB) | 47 s | 463 s |
  | forgejo first HTTP 200 | **67 s** | 629 s |
  | vaultwarden pulled (403 MB) | 97 s | 964 s |
  | vaultwarden `/alive` 200 | **102 s** | 1007 s |

  Page loads from the Pi through slirp take 0.11–0.13 s, first try or
  warm. TCG took 0.40–0.93 s; the NVMM figure is mostly `fetch` startup.
  QEMU's RSS is 1.3 GB, at 7% CPU when idle.
- **P4 exit test: passed.** edk2 → Alpine boots on `-accel nvmm` at smp
  1, 2 and 4; 20 boots each; T4–T7 rerun with the speedups above.

### P5 decision: deferred (2026-11-25)
Stage A meets the §3.5 bar with room to spare. Forgejo's pull, extract
and first 200 take 44 s after dockerd is up (the goal was under 5 min),
and the guest is within 5–20% of native on CPU work. Disk and network
are 5–10× TCG. The GICC exits (about three per interrupt) remain the
largest exit source, but nothing measured is bound by them. Revisit P5
if a multi-VM soak (P7) shows interrupt-heavy guests losing throughput
or the host's CPU going to exit handling.

### P6 FlyNAS integration (2026-11-25)
- **Code.** `util/vmhost.lua`: the arm64 host gains an `nvmm` variant
  (`accel = "nvmm"`, `emulated = false`, same `app_cpus`) chosen when
  `/dev/nvmm` exists (an open that fails with "Permission denied" still
  counts: www can't open it, the helper can). `flynas-helper.c`: on
  aarch64 with `/dev/nvmm`, `-machine virt,gic-version=2 -accel nvmm`
  instead of `virt` + TCG. `install.sh`: `FLYNAS_NVMM=yes` adds
  `nvmm_load` to loader.conf and kldloads nvmm when `machdep.hyp.el2=1`.
  It is opt-in, and the Pi install does not use it: during development
  nvmm is loaded by hand (§5, never autoload until P7 passes).
  `bin/arm-flynas-runtime`: `ONLY=helper` with a relative `WORK` failed
  silently (exit 1, stale tgz); `WORK` is now made absolute.
- **Stop was a power cut.** The first Pi run passed install, 200 and
  SSO, then Forgejo never answered after Stop/Start. Read from the guest
  disk (`qemu-img convert` + `debugfs -c`), Forgejo exited at every start
  with "no valid PEM data found in /data/gitea/jwt/private.pem"
  (`results/p6-forgejo-powercut.log`). The API sent ACPI powerdown and
  the helper SIGTERMed QEMU at once (SIGKILL after 3 s), so the key
  Forgejo had written 20 s earlier was still in the guest's page cache.
  The TCG runs had stopped 20 min after first use, after writeback. Not
  an NVMM bug, and x86 had the same exposure. Fix in `api/vms.lua`:
  Stop waits up to 60 s for the guest to power off before the helper's
  force stop (Alpine with acpid powers off in 2 s; Forgejo in ~15 s).
  QMP serves one client at a time, so a busy monitor (no greeting) is
  not "stopped": `qmp.alive()` (bare connect) decides that, both for the
  wait and for the VMs list. The VM UI tests now confirm Stop through
  the API; their text check had matched stale text and never waited.
- **Pi, `test-pi-vms.mjs` with `ACCEL=nvmm`** (`results/p6-ui-forgejo2.log`):

  | step | NVMM | TCG (T8) |
  |---|---|---|
  | install (4 vCPU, 2 GB) | 1 s | — |
  | first HTTP 200 after Start (fresh guest, docker pull) | **146 s** | ~1000 s |
  | SSO round trip via FlyNAS OIDC | OK | OK |
  | Stop (graceful) | ~15 s | instant (force) |
  | Start → HTTP 200 again | **62 s** | 556–622 s |

- **x86 `run-all.sh`: 7/7** (`results/p6-x86-suite5.log`). An earlier
  Seafile failure was a leftover `seafiletest.img` from an aborted run
  ("disk image already exists"); the test now saves a screenshot.
- **P6 exit test: passed.** Forgejo installed from the UI reaches its
  first 200 in 146 s (goal: under 5 min); stop/start/delete and SSO pass
  on the Pi under NVMM; x86 suite 7/7.

### P7 soak (2026-11-25)

`tools/ports/qemu-pi/pi/soak.sh 12 500` on the Pi (kernel #2 P2 build,
`nvmm.ko` kldloaded by hand, 4 GB swap on vn0); log
`results/p7-soak.log`. Two Alpine guests under NVMM (A and B, 4 vCPU
each on 4 cores) run `soak-guest.sh`: 128 MB of urandom written with
fsync, caches dropped, read back and compared by sha256, forever, over 7
distinct regions. After each verified write the guest records the region
and hash; after a restart it re-checks that region first
(`resume-check`).

- **12 h, 05:31–17:34 UTC.** Final status per guest (iterations, ok,
  mismatches, guest dmesg errors): A `50 1490 0 0`, B `140 1488 0 0`.
  The ok counts include every resume check. No mismatches.
- **15 × kill -9 of a QEMU** every 45 min during the write loop,
  alternating A and B. Each guest was back up in 21–33 s (13 of 17
  boots in 27 s) and its last fsynced region verified.
- **500 VM create/run/destroy cycles** in 1438 s, 0 failed.
- **Host:** no panic, no hang, 0 suspicious dmesg lines, nvmm still
  loaded, 526,581,754 user exits. Peak SoC temperature 73 °C (the
  2.4 A supply held at 1200 MHz).
- **Memory pressure was weaker than intended.** The hourly round filled a
  tmpfs, but `mount_tmpfs` capped it at its ~4 GB default, which fit
  beside the guests, so swap use barely moved (22–29 k blocks). A manual
  round with `mount_tmpfs -s 5632m` and 5.5 GB filled pushed ~2 GB of
  guest and host memory to swap. Both QEMUs survived and both guests
  stayed clean (A 174, B 172 ok, 0 mismatches). `soak.sh` now sizes the
  tmpfs explicitly for the next run.
- An unrelated find during the run: FlyNAS's nginx worker 0 segfaulted
  every ~2h38m on the Pi (and ~18/day on x86 since 2026-10-02). It was a
  SQLite double close in `lua/util/db.lua`, fixed in dfly `7be3dc2`, with
  no crash on either host in the 5 h after the fix.
- **P7 exit test: passed.** Per §5, autoloading nvmm on the Pi
  (`nvmm_load="YES"`) is now allowed; that is a separate decision.
- nvmm now autoloads on the Pi: `install.sh` sets `nvmm_load="YES"` in
  rc.conf. Verified by a reboot.

### Network and wake latency (2026-11-25, fork `c2d441328e`)

Test bed: `pi/netvm.sh up nvmm` boots a 4-vCPU Alpine guest on tap60 in
the FlyNAS bridge, with a pf rdr from genet0:5401 to the guest's
`netbench.py server`. `netbench-guest.sh` and `netbench-native.sh` drive it
from the Linux host. Results are in `results/net-native.log`,
`net-guest-before.log` and `net-wakeup-fixed.log`.

**The bug: a kicked idle vCPU slept out the guest's timer tick.** In the
guest, a pipe ping-pong between vCPUs took exactly ~997 µs, and TCP
request/response was ~1 ms. QEMU parks an idle vCPU thread in
`ppoll(NULL, 0, deadline, mask)` (our `nvmm_wfi_sleep`) and kicks it with
`pthread_kill(SIG_IPI)`. `dopoll()` sends `nfds == 0` to `nanosleep1()`.
For a remaining time under one tick, `clock_nanosleep1()` used a systimer
plus a bare `lwkt_deschedule_self()`, with no PCATCH. The signal was
queued but nothing woke the thread, so it slept until its deadline (the
next guest timer, 1 ms at the guest's HZ=1000) and then returned EINTR.

The bug is MI and hits x86 too. It reproduces natively with `pi/wakepong
sig 300 0 0 T`: per wake ≈ T/2 for any T under a tick (T = 9 ms gives
4.5 ms, T = 1 ms gives 504 µs). Tick-sized timeouts take the PCATCH
tsleep path and were fine. The fix uses `tsleep(PCATCH | PINTERLOCKED)`
woken by a systimer, as kevent's `precise_sleep()` already does.

Ruled out on the way: QEMU's WFI/kick logic, LWKT run-queue order (an
experiment that yielded to a thread ahead of the vCPU before guest entry
changed nothing), tokens, and IPI suppression via `gd_npoll`.

| | native | guest before | guest after |
|---|---|---|---|
| sig wake, ppoll(0 fds, 1 ms) | 504 → 2.3–8.6 µs | | |
| pipepong across vCPUs p50 | | 997 µs | 155 µs |
| pipepong same vCPU p50 | | | 26 µs |
| TCP rr p50 (min) | 179 µs (96) | 996 µs (621) | 628 µs (522) |
| TCP rr trans/s | 5523 | 959 | 1510 |
| TCP send / get MB/s | 96 / — | 27.5 / 19.7 | 27.7 / 19.1 |
| UDP 64 B: host sends / guest receives (pps) | | 185k / 2.7k | 174k / 4.0k |

**Still open (the next bottlenecks):**
- Throughput didn't move: about 28 MB/s in and 19 MB/s out, against
  96 MB/s native.
- UDP into the guest delivers only ~2% of the offered packets.
- Each rr transaction costs ~14 MMIO exits to userland (virtio-mmio plus
  the emulated GIC) and ~5 WFI exits.

Candidates, roughly in order:
- Find where UDP drops (bridge/tap queue, QEMU's tap read loop, or the
  virtio rx ring).
- Count exits per packet, then decide on the in-kernel vGIC (§3.5 stage
  2) and ioeventfd-style virtio notify.
- Adaptive GENET RX coalescing. The hardware has a frame threshold and
  a ring timeout; `if_genet.c` sets neither.

Also seen, not chased: kevent without KEVENT_TIMEOUT_PRECISE, and
`pthread_cond_timedwait` (umtx), round a 1 ms timeout up to 20 ms (two
ticks at hz=100).

### Network latency and throughput (2026-11-26, fork `5ee4953031`..`66f285a318`)

Same test bed, with the guest NIC at `rx_queue_size=1024`. Both the
latency probes and the exit counts used here are gone from the committed
code. The first were timestamps in QEMU's tap, GIC, virtio-net and nvmm
paths; the second were per-ping exit deltas from `debug.nvmm_exits`.

**Where a ping spent its time in QEMU (tap read → reply write), before:**
~200–230 µs.

| Segment | µs | Cause |
|---|---|---|
| tap read → vCPU IRQ raised | 18 | |
| kick → vCPU running | 71 | a vCPU woken from WFI waited for the BQL that the main loop (the tap reader) still held |
| run → guest reads IAR | 16 | |
| guest IAR → TX notify | ~85–130 | ~7 MMIO exits (GIC IAR/EOI, virtio) |
| TX notify → bottom half | 43 | emulated ioeventfd: the vCPU wrote an eventfd and the main loop ran the notify |

**Changes:**
- **QEMU run loop without the BQL**, as KVM's is. WFI sleeps without it
  too. MMIO dispatch takes the BQL only for devices that need it
  (`prepare_mmio_access`); HVC/SMC and reset take it explicitly. A kick no
  longer sets `exit_request`: it posts its reason, then calls
  `nvmm_vcpu_stop()` (only if the vCPU is inside the run ioctl) and sends
  SIG_IPI. Kick → run fell from 71 to 11 µs.
  - `comm->stop` (fork) closes the window where a signal lands just
    before the run ioctl.
  - `in_run` keeps a kick taken outside the ioctl from leaving a stale
    stop, which cost two extra entries per ping.
  - WFI clears `thread_kicked` before its check, so a kick whose reason
    has already gone can't swallow the next kick's signal.
- **Exit state** (fork): the exit carries `CNTV_CVAL`, so WFI needs no
  GETSTATE. MEMORY/HVC/SMC/SYSREG exits arrive with the GPRs already in
  the comm page.
- **virtio notify in the vCPU thread** (patch 0021): virtio-pci turns
  ioeventfd off under NVMM, and virtio-net flushes the first TX burst
  inline. Notify → TX went from 43 µs to 1 µs.
- **tapwrite** (fork): one `m_uiomove()` cluster per frame instead of a
  chain of 256-byte mbufs. get rose ~39 → ~52 MB/s.
- **GENET** (fork):
  - **RX moderation, adaptive.** Above `dev.genet.0.rx_coal_pps` (20k),
    checked every 100 ms, it interrupts after 16 frames or 50 µs. Below
    that it interrupts per packet, so a lone packet isn't delayed.
  - **TX completions** are reaped in start, in the RX interrupt and in
    the tick. The TX interrupt is unmasked only while the ring is full.
  - Interrupts/s: 64 B flood 40k (the livelock limiter's cap) → 16k;
    TCP send 40k → 9.5k; TCP get ~30k → ~5k.
- **0008:** QEMU built without `-ftrivial-auto-var-init=zero`. That flag
  memset ~70 KB of virtqueue arrays on the stack per packet.

| | native | before (11-25) | now |
|---|---|---|---|
| ping min / avg | | — / 272–314 µs | 129 / 180 µs |
| TCP rr p50 (min) | 179 µs (96) | 628 µs (522) | ~500 µs (270) |
| TCP rr trans/s | 5523 | 1510 | 1940–2007 |
| TCP send / get MB/s | 96 / — | 27.7 / 19.1 | ~61 / 48–57 |
| UDP 1400 B into the guest (pps) | | 7.8k | 21.8k (rx queue 1024) |

The UDP receiver is a Python loop in the guest and is now the limit there,
so the flood numbers no longer measure the VMM.

**A wedge under the 64 B flood, seen once (kernel #4, before GENET
moderation).** CPU1 sat at the 40k interrupt/s livelock cap. Then
`genet0: watchdog timeout -- resetting` repeated every 5 s. TX never
completed after the reset, the console login could not start a shell,
and DDB was the only way in. It did not recur in three later full runs.
With moderation, 30 s at 179k pps left ssh responsive with no console
messages. Why TX stayed dead after `genet_init()` is not known. If it
comes back, start in DDB with the TX ring indices (`tx_prod`/`tx_cons`
against `GENET_TX_DMA_CONS_INDEX`).

**What is left** (rr is still ~2.8× native, per ping):
- ~7 MMIO exits for GIC IAR/EOI and virtio, ~8 userland round trips
  and ~2 WFI exits. Each MMIO exit is a full trip out to QEMU.
- The structural fix is §3.5 Stage B: the guest's GICC on hardware GICV,
  which removes IAR/EOI exits. After that comes an in-kernel notify
  (ioeventfd-like) that wakes a QEMU I/O thread without a userland exit.
- Throughput (~60 MB/s) is bound by the same per-packet exits plus
  QEMU's tap path. The tap devq is fixed at ifqmaxlen (50) and drops
  under floods.

### vGIC Stage B + in-kernel virtio (2026-11-26, fork `367a36889b`, `23a7248b6c`)
Design: §3.5 (Stage B as built) and §3.7. QEMU: `nvmm-arm-gic` and
`nvmm-vdev` in patch 0020. Test guest: `pi/netvm.sh` with `VNET=1`
(in-kernel net on tap60) and `VBLK=FILE` or `QBLK=FILE` (in-kernel or
QEMU virtio-blk); `pi/vbtest.sh vio|qemu` boots it and runs `pi/fio.sh`.

| | Stage A (11-26 a.m.) | Stage B | Stage B + vnet |
|---|---|---|---|
| TCP rr p50 (min / p99) | ~500 µs | 313 (200 / 491) | 275 (197 / 376) |
| ping avg | 180 µs | | 221 µs |
| TCP send / get MB/s | 61 / 52 | 61 / 78 | 80 / 110 |

The 8 GB raw image is on a 4-disk hammer2-raid6 (da0s1–da3s1, 16 GB
slices), with its first 4 GB filled with random data:

| fio | in-kernel blk | QEMU virtio-blk-pci |
|---|---|---|
| seq write 1M qd16 | 77–79 MB/s | 70.5 MB/s |
| seq read 1M qd16 | 192–201 MB/s | 250 MB/s |
| randread 4k qd32×2 | 4170–4346 iops | 3257 iops |
| randwrite 4k qd32×2 | ~850 iops | 813 iops |
| randread 4k qd1 | 660–692 µs | 806 µs |
| 8k write + fsync qd1 | 296 iops, 535 µs | 262 iops, 687 µs |

- Random writes are bound by hammer2: an exclusive vnode lock per write,
  plus COW on four USB SSDs.
- A first run on a sparse image looked 2–3× faster, because reads of
  holes are nearly free. Benchmark only on filled images.
- **ENOSPC at 59% df:** hammer2-raid6 does not reclaim on its own.
  - Random overwrites of the image left ~14 GB unreclaimed in ~10 min of
    fio. Then QEMU paused on `io-error`, and the in-kernel device
    counted `blk_err`.
  - Two `hammer2 bulkfree` passes (stage, then free) brought used space
    from 18.4 GB down to 4.9 GB.
  - Fixed by auto reclaim (hammer2-raid6 `8b23e35`, see below).
- **FreeBSD `timeout(1)` reaps all descendants**, so `timeout sh netvm.sh up`
  kills the backgrounded QEMU when it returns.
- **Seen once:** QEMU's VDEV op got ENODEV from `tap_kattach()`, and it did
  not recur. `vnet_create` now logs the fp/vnode/dev-ops state when the
  attach fails.

### Sequential I/O and auto reclaim (2026-11-26, fork `1d5675152b`, `7b9b5f4df8`; hammer2-raid6 `8b23e35`)
`pi/seqtest.sh vio|qemu [WORKERS]` remounts the array (cold cache),
boots the guest and runs four 12 s fio jobs on vblk0.

- **arm64 `pmap_fault_page_quick`** was a stub returning NULL, so each
  guest-page hold in vblk took the full `vm_fault_page()`. The real
  version (PTE lookup under `pm_spin`, hold or busy) closed most of the
  read gap.
- **Worker count** (`debug.nvmm_vio.blk_workers`, 8/16/32) made no
  difference. Default 16.
- **Write sequential hint** (`debug.nvmm_vio.blk_wseq`, default 1):
  hammer2 then writes behind the stream. Without it 70–77 MB/s.

| fio (kernel #8+) | in-kernel blk | QEMU virtio-blk-pci |
|---|---|---|
| seq read 1M qd16, cold | 206–208 MB/s | 213.5 MB/s |
| seq read 1M qd16, warm | 318–321 MB/s | 332 MB/s |
| seq read 128k qd4 | 253–271 MB/s | 251 MB/s |
| seq write 1M qd16 | 80–95 MB/s (hint) | 83–84 MB/s |

**Auto reclaim** (hammer2-raid6 `docs/capacity.md`, "Auto reclaim"): the
per-device bulkfree thread runs two passes when the data rows or the
metadata zone fall under `vfs.hammer2.autoreclaim_pct` (default 25%)
free. `pi/reclaimtest.sh [SECS]` runs fio randwrite 4k qd16 on vblk0 and
samples df, `autoreclaim_runs` and `blk_err`. 10 min from 66% used: one
run at 73% freed 139648 rows (23.2 GB -> 6.1 GB used) within a 15 s
sample, `blk_err` 0, fio 730 iops throughout.

- Space amplification under 4k random overwrites is large: about 30 MB/s
  of rows consumed for 2.9 MB/s written. A row is held until its last
  live column dies (no hole reuse), so each rewritten 4k block can pin a
  64 KB column. Reclaim keeps up with it, but a denser layout for small
  overwrites (database pages) would cut the churn.
- The timed wait of the upstream bulkfree thread never returned:
  `hammer2_thr_wait_any()` tested `ETIMEDOUT`, but `tsleep()` returns
  `EWOULDBLOCK`.

### Guest filesystems (2026-11-26)
A guest's disk is a file on hammer2-raid6: a qcow2 overlay of the Alpine
cloud image for app VMs, raw for plain VMs. hammer2 checksums it, keeps
RAID6 parity and snapshots it, but that does not make the guest's
journal redundant. Each layer covers a different failure:

- **hammer2** returns exactly the bytes it was given, through bit rot, a
  dead disk or a host power cut.
- **the guest journal** (ext4 by default, `data=ordered`) makes the
  guest's own multi-block updates atomic. To hammer2 those are unrelated
  sector writes, so a guest killed between two of them leaves a
  half-done update that ext2 could only `fsck` (minutes, `lost+found`).
  A hammer2 snapshot of a VM is crash-consistent: with a journal it
  mounts clean, without one every snapshot or restore needs `fsck`.

So guests keep ext4 (or XFS), and the app recipes
(`lua/recipes/*.yaml`) apply what does help:

- `noatime` on `/` (fstab and a remount): an atime update is a
  copy-on-write on the host.
- a weekly `fstrim` (`/etc/periodic/weekly/fstrim`, crond enabled):
  with `discard=unmap` on the helper's `-drive` (flynas-helper vmstart)
  qcow2 frees the clusters and reuses them, so the image does not grow
  with deleted data. QEMU cannot punch holes in a raw file on DragonFly
  (no `FALLOC_FL_PUNCH_HOLE`); the block layer drops the ENOTSUP, so the
  option is harmless there. The in-kernel vblk (§3.7) takes discard and
  write zeroes for any image, raw included: it writes zeros, and hammer2
  frees an all-zero block at flush instead of storing it (files with a
  check code, the default). Only whole 64 KB blocks of a discard are
  zeroed (`discard_granularity` 65536). The space is back after
  bulkfree, which auto reclaim runs when a zone gets low. Pi
  (`pi/discardtest.sh`): `blkdiscard` of 2 GB in 12 s, reads back zeros,
  2052 MB freed by two bulkfree passes, unaligned `blkdiscard -z` exact.
- never `nobarrier`, never a database's fsync off, and keep InnoDB's
  doublewrite and Postgres's `full_page_writes`: a 16 KB or 8 KB page is
  several 4 KB guest sectors and hammer2 cannot stop a crash tearing it.

### virtio-fs prototype (2026-11-27)
Design and option choice in §3.8. In-kernel device type 3
(`NVMM_AARCH64_VDEV_FS`) in `nvmm_aarch64_vio.c`, FUSE 7.28 over DragonFly
VFS from the vblk worker kthreads; QEMU `-object
nvmm-vdev,dev=fs,file=DIR,tag=TAG` (patch 0020). Test guest:
`tools/ports/qemu-pi/pi/fsvm.sh` (slirp only, `DIRECT=1` at first because of the
EFI hang in §3.8). Pi, kernel #14, test module loaded from
`/vm/vfs/nvmm-vfs.ko` (not installed in `/boot/kernel`; the old one is
backed up as `nvmm-pre-vfs.ko`), share on the RAID6 hammer2 `/data`,
Alpine 6.18 guest, 4 vCPU / 2 GB, seafpi running idle alongside.

- **Functional:** create, cat, rename, hard link (nlink 2), symlink and
  readlink, chmod, chown, truncate, utimes, 500-file readdir + partial
  unlink + rmdir, `mv -n`, rename onto own hard link, mkfifo; `mknod c`
  gets EPERM; absolute symlinks resolve in the guest's namespace and `..`
  of the mount root is the guest's parent (no host escape). A 512 MB
  random file: same sha256 in the guest (after drop_caches) and on the
  host.
- **Throughput (2 GB, MB/s):** dd write 1M conv=fsync 95.3, dd read
  (guest cache dropped) 193; fio buffered 1M qd16 write 69.8 / read 128,
  128k qd4 write 62.1 / read 125; fio direct 1M qd16 write 69.6 / read
  166. vblk reference (§3.7, not the same session) 80–95 / 206–321.
- **Counters:** 86k requests, errors are lookups' ENOENT, no broken
  queues; fs_nodes and fs_fhs back to 0 after guest shutdown.
- **EFI fix (2026-11-27, Pi kernel #15, fork `a85b2c7402`, gtimer
  EL0VCTEN `4854f41e14` in the same kernel):** module installed as `/boot/kernel/nvmm.ko` (old one
  kept as `nvmm-pre-vfs.ko`). `fsvm.sh up` without `DIRECT` (EFI pflash,
  as FlyNAS VMs boot) comes up in 24 s with the fs device. The firmware's
  driver sends one request; then Linux mounts it. The same functional
  list passes, a 512 MB random file has the same sha256 in the guest
  after drop_caches and on the host, and fs_nodes and fs_fhs are back to
  0 after shutdown. seafpi (vnet + qcow2 disk) boots and serves on the
  same module.
- **After the #15 reboot** nothing brought seafpi back by itself: the
  RAID6 array holding its image (`@VBLK` on da0s1-da3s1, mounted at
  `/data/r6pi`) is a hand mount, not a FlyNAS volume, and FlyNAS does not
  start VMs at boot (the DB row still said `running`). By hand: mount the
  array, `flynas-helper vmstart ...`, then `netbridge up genet0`, `addm`
  the tap to flynas0, rewrite `dhcp-hosts`/`fwd-spec` from the DB,
  `dhcpreload`, `pffwd genet0` (what `vmnet.lua` does). VM autostart at
  boot was a FlyNAS gap. **Closed 2026-11-27:** per-VM `autostart`,
  `lua/vm_autostart.lua` (boot-time reconcile + start through the API's
  own start path), `rc.d/flvms` (ACPI powerdown at host shutdown), and
  the array in fstab (`/dev/serno/...s1:...@VBLK /data/r6pi hammer2
  rw,noauto`, mounted by `rc.d/flvolumes`). A `shutdown -r now` of the
  Pi on #15 powered seafpi off in 19 s, and seafpi came back on its own:
  Seahub 302 on :20001 and the fileserver on :21001, ~80 s after FlyNAS
  started (FlyNAS-plan.md progress log, 2026-11-27).
- **Left:** FlyNAS helper/recipe integration, a same-session vblk
  comparison, xattrs/READDIRPLUS/uid squash/DAX.
