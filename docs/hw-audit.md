# Raspberry Pi 4 hardware audit: what the port leaves unused (2026-11-27)

The Pi 4 is a low-power CPU (4x Cortex-A72 r0p3 at 1200 MHz, ARMv8.0, no
crypto extensions). Every throughput investigation so far ended CPU-bound,
so any work the hardware can take over, and any CPU feature left unused, is
free throughput. This audit compares what the BCM2711 board offers with what
the DragonFly arm64 port (fork `bbd46d33f9`), the base userland and the
hammer2-raid6 overlay (`4c9d12b`) use today. It ends with a ranked top 10
and a measurement plan for the uncertain items.

**Method and limits.**
- Code was read in the fork and checked against Linux v6.12 (`bcmgenet.c`,
  `pcie-brcmstb.c`, `sdhci-iproc.c`) and FreeBSD main (`if_genet.c`) for the
  hardware facts. Copies are in the session scratchpad, not in a repo.
- On the Pi (kernel #17, uptime 15 min, the `kernel` agent's RAID6 suite
  running and holding the Pi lock) only read-only commands were run:
  `sysctl`, `dmesg`, `vmstat -i`, `pciconf -lvc` and `pciconf -r`.
- The libc string routines were disassembled from `tools/pisd/root/lib/libc.so.8`.
- **No benchmarks were run.** A gain is "measured" only where an earlier doc
  measured it (cited). Every other figure is an estimate, marked *(est.)*.
  These estimates come from instruction counts and published A72 timings.
- Some features are already used well. They are listed too, so nobody
  re-audits them.

---

## 0. Summary

**Biggest surprises:**
1. **Every GENET transmit is copied a second time.** The non-coherent busdma
   bounces any DMA piece whose start or length is not 64-byte aligned
   (`hw.busdma.bounce_edge`). Almost no TX mbuf is aligned like that. The
   rule protects buffers that the *device writes* (shared cache lines). A
   buffer the device only reads needs a clean, not a bounce. So all host
   egress pays a full extra memcpy plus bounce-page bookkeeping. That
   includes every Seafile download leaving a VM.
2. **libc's `memcpy`/`memmove` copy 4 bytes per loop.** When the source and
   destination differ in alignment mod 4, they copy 1 byte per loop.
   `strlen`, `memcmp` and `memchr` are byte loops. There is no
   `lib/libc/aarch64/string/`, so the generic BSD C files are used
   (`bcopy.c` has `typedef int word`).
3. **GENET runs with no offloads at all.** There is no RX checksum check, no
   TX checksum insertion and no status block. FreeBSD and Linux both enable
   all three. Every received TCP segment is checksummed in C on the host,
   and again in the guest, because the in-kernel virtio-net cannot offer
   `GUEST_CSUM` without a verified checksum to pass on.
4. **The SD card moves data through a 4 KB *uncached* bounce buffer, with an
   interrupt every 4 KB.** The path is SDMA, because ADMA2 is not
   whitelisted for EMMC2. Linux uses ADMA2 on this controller.
5. **The PCIe root complex lacks Linux's `RCB_MPS_MODE` and `RCB_64B_MODE`
   bits.** Without them, completions for the VL805's reads (all USB disk
   *writes*) may be split at a 64-byte boundary instead of MPS (128 B). This
   is one register write to try.
6. **The CPU can clock higher.** The firmware reports max 1500 MHz because
   `config.txt` has no `arm_boost=1`. Rev 1.4+ boards (all 8 GB boards) are
   rated for 1800 MHz with it. That is +25% / +50% on every CPU-bound path,
   gated only by the power supply and cooling. The user decided on
   2026-10-14 to stay at 1200 MHz on the current 2.4 A supply. On a 4 A
   supply (2026-12-17) psutest and the full RAID6 suite (654/0, peak
   36.5 C in the aluminium case) passed at 1500 MHz with no under-voltage
   or throttling, and 1500 became the default (`hw.bcmmbox.arm_mhz`).

**Already near the hardware limits** (don't spend time here):
- 4-disk raw reads reach 364 MB/s (dfly-arm.md, Progress 9a). That is the
  published VL805 + PCIe Gen2 x1 ceiling (about 350–380 MB/s).
- 64-bit DMA from the VL805 to all 8 GB means no full-page bounces.
- MAXPHYS is 1 MB. The SSDs' write caches are on, with real FLUSH.
- UNMAP works. ASPM is off, and xHCI IMOD is 40 µs.
- NEON is in use for RAID6 P/Q and for kernel Adiantum.
- RNG200 feeds the entropy pool. The thermal sensor and watchdog are
  attached.

The **top 10 is in §8**, the **measurement plan in §9**.

---

## 1. CPU

### 1.1 Clock, power and thermals

| | Hardware | Today | Evidence |
|---|---|---|---|
| ARM clock | BCM2711 C0 rev 1.4+: 1800 MHz with `arm_boost=1`, 1500 MHz without | 1500 MHz since 2026-12-17 (1200 before), set through the mailbox (`hw.bcmmbox.arm_mhz`, fork `85d170c76b`; set 1200 on a 2.4 A supply) | dmesg `bcmmbox0: ARM clock 1500 MHz (max 1500)`; `tools/pisd/boot/config.txt` has no `arm_boost` |
| Throttling | Firmware caps at 80 °C (soft) and 85 °C (hard), and reports under-voltage | All `hw.sensors.bcmmbox0.indicator*` Off; SoC 65 °C under the suite | sysctl on the Pi |

- **Gap:** 300–600 MHz of headroom (+25% to +50% per core *(est.,
  linear)*). The cost is not software:
  - Memory note: at 1500 MHz the current 2.4 A supply reported
    under-voltage 29 times in a 65-minute suite.
  - A 4-core stress run without a heatsink reached 82.8 °C.
- **Needed:** the official 5.1 V / 3 A supply, plus a heatsink or fan. Then
  `arm_boost=1` in `config.txt` and `hw.bcmmbox.arm_mhz=-1` (max).
- **Effort:** none in code. **Risk:** brown-outs corrupting writes, if the
  supply is not changed. This is listed for completeness. It is the user's
  call, and earlier they said no to 3 A testing.
- **DVFS:** a governor gains nothing on a NAS that is busy when it matters.
  Keep a fixed clock.

### 1.2 Kernel copy routines

| Routine | Today | Comment |
|---|---|---|
| `memcpy`/`memmove`/`memset` | 64 B per loop, 4x `ldp`/`stp` of X registers, no prefetch, no alignment prologue (`sys/platform/arm64/aarch64/memcpy.S:56,101,146`) | Good. On the A72 an X-register `ldp` already moves 16 B/cycle, the width of the load path. NEON (`ldp q`) would not copy faster and needs `kernel_fpu_begin()` |
| Page zeroing | `dc zva` loop (`pmap.c:2782`) | Good |
| `copyin`/`copyout` | 64 B per loop, but eight **single** `ldtr`/`sttr` (8 B each) on the user side (`copyio.S:105,146`) | Half the issue rate of `ldp`/`stp`. Linux's uaccess also uses single LDTR/STTR, so this is parity, not a bug |
| `bcopy` in bounce sync | `bcopy` → `memmove` (`busdma_machdep.c:1476,1509`) | Good |

- **Gap:** `copyout` is the hot copy on the file read path (25% of a
  2-disk raw read profile in Progress 6e, 57% once bounces were gone).
  - The A72 has no PAN, and the range is checked against
    `VM_MAXUSER_ADDRESS` first (`check_user`). So a plain `ldp`/`stp` body
    with the same fault handler would be safe: user pages that EL0 can't
    read are unmapped, not kernel-only.
- **Expected:** up to 2x for L1/L2-resident copies; small for DRAM-bound
  copies, since Pi 4 copy bandwidth is about 2–3 GB/s *(est.)*.
  **Effort:** small. **Risk:** low with `copytest.exp` (all alignments).
  - Measure first (E4): most `copyout` sources are just-DMA'd buffer-cache
    pages, which are not in cache.

### 1.3 libc string routines (userland)

- **Today:** `lib/libc/string/Makefile.inc` takes `${MACHINE_ARCH}/string`
  only if it exists, and there is no `lib/libc/aarch64/string/`. The
  disassembly of `libc.so.8` on the Pi image shows:
  - `memcpy`: a 4-byte `ldr w`/`str w` loop. When `(src ^ dst) & 3 != 0`,
    the whole copy runs as a byte loop.
  - `strlen` (7 instructions), `memcmp` and `memchr`: byte loops.
  - `memset`/`bzero`: word stores.
  - No `ldp`/`stp`, no NEON.
- **Hardware:** NEON plus 16 B/cycle loads. ARM's
  [optimized-routines](https://github.com/ARM-software/optimized-routines)
  (MIT/Apache-2.0) has A72-tuned `memcpy`, `memset`, `strlen`, `strchr`,
  `memchr`, `strcmp` and `memcmp`. FreeBSD 14 uses them in
  `lib/libc/aarch64/string/`.
- **Expected:**
  - Misaligned copies: about 3–5x (byte loop ≈ 0.9 GB/s → ≥ 3 GB/s *(est.)*).
  - Aligned L1/L2 copies: about 2x. String scans: 4–8x.
  - The whole-system share is unknown. Host consumers are nginx and
    LuaJIT (FlyNAS UI and API), sshd/sftp, rsync, sqlite, QEMU's control
    paths, and anything built from ports. The VM data path no longer goes
    through QEMU.
- **Effort:** small. Import the `.S` files and add
  `aarch64/string/Makefile.inc` and Symbol.map entries.
  **Risk:** low. The routines are widely used, but run a libc test sweep
  over alignments.

### 1.4 Internet checksum

- **Today:**
  - `in_cksum_range()` (`sys/netinet/in_cksum.c`) does its bulk in
    `asm_ones32()`, which on arm64 is a C loop of 32-bit loads into a
    64-bit sum (`support.c:144`).
  - `sys/sys/in_cksum.h:84` keeps the x86 `adc` versions for x86 only,
    and the portable ones are C.
  - The kernel is `-mgeneral-regs-only`, so nothing is vectorised.
- **Where it runs:**
  - every TCP/UDP packet the host terminates;
  - `vnet_csum()`/`vnet_tso()` (`nvmm_aarch64_vio.c:1100,1196,1244`), which
    sum every segment a guest hands over with `NEEDS_CSUM`/TSO. That is all
    VM egress: Seafile downloads.
- **Gap:**
  - An `ldp` + `adds`/`adcs` 64-bit loop sums 16 B per 2–3 cycles,
    against 4 B per ~1.5 cycles today (2–4x *(est.)*).
  - A NEON `uadalp` loop under `kernel_fpu_begin()` for ≥ 512 B is faster
    still, but the FPU save costs about 1 KB of register traffic per call.
- **Expected:** at 110 MB/s, today's loop ≈ 4–7% of a core *(est.)*; after,
  1–2%. **Effort:** small (an `in_cksum` .S like FreeBSD's
  `arm64/arm64/in_cksum.c`). **Risk:** low. Test against the C version.

### 1.5 CRC32 instructions, hashes and compression

The A72 has the ARMv8 CRC32 extension (`crc32cx`: 8 B/cycle with 3
interleaved streams, about 9 GB/s at 1.2 GHz *(est.)*). Nothing uses it:

| User | Today | Evidence |
|---|---|---|
| hammer2 data check (default) | `XXH64` in C (`HAMMER2_CHECK_DEFAULT = XXHASH64`) | `local_hammer2_disk.h:736`, `local_hammer2_io.c:2061`. The Pi counted `vfs.hammer2.process_xxhash64` = 8.1 GB in 15 min of the suite |
| hammer2 `CHECK_ISCSI32`, freemap and volume header `icrc32` | `iscsi_crc32()` → slicing-by-8 table code | `sys/libkern/icrc32.c:777`, tables at :250 |
| Compiler | No `-mcpu`/`+crc` anywhere | `sys/platform/arm64/conf/kern.mk`; `bin/arm-*` pass none. The ACLE `__crc32cd` is therefore unavailable |

- **XXH64** needs 8 64-bit multiplies per 32 bytes. On the A72 that is
  about 1.5–2 GB/s per core *(est.)*, or about 5–7% of a core at 100 MB/s
  of reads or writes.
- **Options:**
  - (a) Make `iscsi_crc32[_ext]` use `crc32cx`. Build that one file with
    `-march=armv8-a+crc`, as the NEON files are built. This speeds up
    metadata CRCs at once.
  - (b) Let users pick `hammer2 setcheck crc32` for bulk data such as VM
    images, now backed by the hardware CRC. It is weaker (32-bit), but
    enough to *detect* bad columns for RAID6 self-heal.
  - (c) A new check type, XXH3-64 with NEON (about 3x XXH64 *(est.)*).
    This is an on-disk format addition.
- **Expected:** (a) small, since metadata is a small share; (b) the data
  check falls from ~6% to ~1–2% of a core at 100 MB/s *(est.)*.
  **Effort:** (a) small, (b) none beyond (a), (c) medium.
  **Risk:** (c) means format and userland changes.
- **LZ4:** `cw_lz4_ns / cw_lz4_cnt` on the Pi is 272 µs per block, about
  240 MB/s per core if the blocks are 64 KB.
  - NEON does not help LZ4 much. The real waste is compressing data that
    is already compressed: Seafile stores zlib-compressed blocks inside
    the VM image.
  - hammer2's heuristic still tries every 8th block after 8 failures
    (`local_hammer2_strategy.c:1206,1290`).
  - `hammer2 setcomp none` on `/data/r6pi/vms` saves that remainder at no
    cost.
- **zlib (base libz, hammer2's optional zlib):** C only. zlib-ng or
  libdeflate would add NEON adler32 and CRC32-instruction crc32, about
  20–40% faster inflate *(est.)*. This is low priority: rsync `-z` and
  hammer2 zlib are rare here.

### 1.6 Crypto

- **Kernel (dm-crypt):** done.
  - Adiantum uses 4-way NEON ChaCha12 and NEON NH. XTS uses bitsliced
    NEON AES (`sys/crypto/aes_neon/`, `Makefile:47-60`).
  - Measured: Adiantum 199 MB/s/core at 4 KB sectors, and 53 / 124–156 MB/s
    write / read on encrypted RAID6 (hammer2-raid6 `docs/encryption.md`
    §6.6–6.7).
  - Poly1305 is C, but it covers only the 16-byte hash input, so it costs
    nothing.
- **Base userland:**
  - LibreSSL is built `-DOPENSSL_NO_ASM` on every non-x86_64 arch
    (`lib/librecrypto/Makefile:43-44`). The tree has no aarch64 assembly
    at all.
  - sshd/sftp/scp and rsync-over-ssh therefore run ChaCha20-Poly1305 in C.
    A NEON ChaCha20 (OpenSSL's `chacha-armv8.pl`, or a port of our
    adiantum_neon ChaCha core) is 2–3x on the A72 *(est.)*.
  - nginx's TLS belongs to the `openssl` agent and is not covered here.
- **Effort:** medium (one NEON ChaCha20 for libcrypto, plus a Poly1305 in
  64-bit C). **Risk:** low with the known-answer tests.

### 1.7 Compiler tuning

- **Today:** the kernel, world and FlyNAS runtime build for generic
  `armv8-a` (`kern.mk`, `bin/arm-flynas-runtime` uses `-O2` only).
- **Gap:** `-mcpu=cortex-a72` gives the A72 scheduling model, plus `+crc`.
  Expect 1–3% *(est.)* on integer code.
- **Effort:** trivial (kernel `kern.mk`, world `CPUTYPE`, the runtime's
  CFLAGS). **Risk:** the images then won't run on A53-only boards. That
  doesn't matter: the target is the Pi 4 (and Pi 400/CM4, also A72).

### 1.8 Atomics and barriers

- **Today:**
  - Every read-modify-write atomic is an `ldaxr`/`stlxr` loop with
    `__ATOMIC_SEQ_CST`, plus a trailing `dmb ish`. The `_acq`/`_rel`
    variants are the same.
  - `atomic_load_*` is LDAR and `atomic_store_*` is STLR
    (`sys/cpu/aarch64/include/atomic.h:38-85`).
  - This is the deliberate v1 choice (dfly-arm.md §3.7), because MI code
    relies on x86 locked-op store→load ordering (IPI queue handshakes).
- **Hardware:** no LSE on the A72, so LL/SC is right. The cost is the extra
  `dmb ish` (tens of cycles when stores are pending) on every refcount,
  spinlock, token and mbuf/vm_page atomic.
- **Gap:** relax only the *proven* sites:
  - `atomic_fetchadd` refcounts (`_rel` on decrement, `dmb ishld` on the
    0 transition, as Linux does);
  - spinlock acquire (`ldaxr` only) and release (`stlr`).
- **Expected:** 2–5% of system time *(est.)*, unmeasured.
  **Effort:** medium. **Risk:** high (rare SMP bugs). Measure with
  `smp_stress.c` and a pctrack profile first (E9).
- `cpu_pause()` = `yield`. That is fine: `yield` is a NOP hint on the A72.

### 1.9 Cache maintenance and non-coherent DMA

- **Confirmed non-coherent:**
  - The DT has no `dma-coherent` anywhere (dfly-arm.md §2).
  - `hw.busdma.coherent=0`, `dma_align=64` (the CTR_EL0 writeback granule).
- **Today** (`busdma_machdep.c:1384` `map_cacheops`,
  `cpufunc_asm.S:59-68`):
  - PREREAD: `dc civac` over the buffer. POSTREAD: `dc ivac` (edges
    `civac`). PREWRITE: `dc cvac`.
  - Each range call re-reads `ctr_el0` and ends in its own `dsb sy`. One
    sync of an N-chunk map (e.g. a 64 KB buffer-cache buffer in 16
    discontiguous pages) issues N `dsb sy`, and each waits for all
    earlier `dc` operations to finish before the next chunk starts.
  - Measured cost: 16% of a 2-disk read profile at 240 MB/s (Progress 6e).
- **Gaps:**
  1. **Edge bounce on buffers the device only reads** (`piece_needs_bounce`,
     `:387`; `tag_set_bounce` sets `BUS_DMA_BOUNCE_EDGE` on *every* tag,
     `:409`).
     - The comment at `:72` says "the load cannot tell a read from a
       write, so writes bounce too".
     - For a PREWRITE-only buffer, sharing a line is harmless: the clean
       writes the CPU's line back, and the device never writes. So the
       bounce is pure cost. The worst case is GENET TX (§2).
     - Live counter: `hw.busdma.edge_bounces` grew about 1970 pieces/s
       during the disk suite. Those are UAS IUs and CAM sense data, which
       are small.
     - **Fix:** a load flag, as NetBSD's `BUS_DMA_WRITE`, or a tag flag,
       that skips the edge rule. Use it in genet TX, xhci OUT, umass/uas
       command IUs, and anywhere else a buffer only goes to the device.
       **Effort:** small. **Risk:** low.
       - Never set it on a map that will be synced PREREAD. An audit check
         in `hw.busdma.debug` can enforce that.
  2. **One `dsb sy` per map, not per chunk.** Split `dcache_op` into a
     no-barrier loop plus one trailing `dsb sy` in `_bus_dmamap_sync`, and
     read `ctr_el0` once at boot. **Expected:** a few percent of the
     cache-maintenance time *(est.)*. **Effort:** trivial. **Risk:** low.
  3. The remaining two passes per DMA read are inherent to a non-coherent
     SoC. Linux does the same: clean before, invalidate after.

### 1.10 FPU/NEON context

- **Today:** eager switching. Every heavy switch saves and loads all 32 Q
  registers (`swtch.s:156,184`). `kernel_fpu_begin()` stores and reloads
  the full state with two atomics (`machdep.c:1121-1142`), about 300–500
  cycles *(est.)*. The parity, Adiantum and XTS calls amortise that over
  ≥ 4 KB.
- **Gap:** lazy switching (Phase 9) saves about 1 KB of traffic per switch.
  That is under 0.5% CPU at about 20k switches/s *(est.)*. **Low priority.**

### 1.11 MMU and TLB

| Feature | Hardware | Today |
|---|---|---|
| ASIDs | 16-bit | Used, FreeBSD-style generations (`pmap.c:201-223`) |
| Broadcast TLBI | yes | Used (`pmap.c:306-387`) |
| Kernel DMAP blocks | 1 GB / 2 MB | Used (`pmap.c:40`) |
| User superpages (2 MB) | yes | Not done (`pmap.c:72`) |
| Contiguous-bit PTEs (64 KB) | yes | Not used |
| **Stage-2 2 MB blocks for guest RAM** | yes | **Not done**: the stage-2 pmap maps 4 KB pages (hypervisor.md §3.3) |

- **The VM case matters most.** Seafile runs in a guest, and every guest
  TLB miss is a two-dimensional walk: up to 24 memory references with 4 KB
  at both stages.
  - The A72's L2 TLB has 1024 entries, about 4 MB of reach at 4 KB.
  - Seafile's working set (Go fileserver, Python/gunicorn, MariaDB, Redis)
    is far larger.
- **Expected:**
  - 2 MB stage-2 blocks: 5–15% of guest CPU for memory-heavy workloads
    *(est., from published KVM THP results; unmeasured here)*.
  - Guest RAM must then be physically contiguous in 2 MB chunks. The
    simplest DragonFly-shaped route is a wired, contiguous-allocated VM
    object for guest RAM (an appliance can afford 3 GB of 8 GB wired),
    instead of general superpage promotion.
- **Effort:** medium–high. **Risk:** medium (the stage-2 code paths, and
  dirty tracking would need block splitting, though FlyNAS doesn't
  live-migrate).

### 1.12 PMU / profiling

- **Today:** no PMU driver. Profiling means `options DEBUG_PCTRACK`
  (`ARM64_RPI4_PROF`) PC sampling on the timer.
- **Hardware:** six event counters plus a cycle counter, and per-core
  overflow interrupts (`arm,cortex-a72-pmu` in the DT).
- **Gap:** no cycle- or cache-miss-accurate profiling. Several decisions
  here (copyout, TLB pressure, barrier cost) want `L1D_CACHE_REFILL`,
  `L2D_TLB_REFILL` and `MEM_ACCESS` counts.
- A minimal driver is enough: `PMCCNTR` and four events through a sysctl,
  plus overflow-driven sampling into pctrack.
- **Effort:** small–medium. **Gain:** indirect (it is the measuring
  instrument).

### 1.13 Interrupts

- **Spreading:** SPI n → cpu n % 4 (`gic.c:115,306`), with
  `hw.gic.irq.N.cpu` to pin one. Progress 6e confirmed: ttyu0 on cpu0,
  genet0 on cpu1, sdhci on cpu2, xhci0 on cpu3. That is fine, but by
  accident of the numbering.
  - Under the Seafile load, the vCPU threads and genet compete for cpu1.
    The pinning should come from a profile (E2).
- **MSI:**
  - `pci_brcmstb.c:57,253` has no MSI, so the VL805 (`MSI supports 4
    messages, 64 bit`, per `pciconf`) runs on INTx, shared as irq 159
    with `pcib1`.
  - `xhci_pci.c:148` would use MSI as soon as the bridge offered it.
  - The brcmstb MSI block (32 vectors on one SPI, Linux
    `pcie-brcmstb.c:162`) would sit on `intr_cascade`.
  - **Expected:** small. It saves the level-triggered mask/unmask (GICD
    MMIO) per interrupt and the shared-line dispatch, under 1% at about
    4k interrupts/s *(est.)*. It is the Linux configuration, though.
    **Effort:** medium. **Risk:** low–medium.

### 1.14 Timer and idle

- **Today:** the ARM generic timer (54 MHz, physical timer INTID 30). The
  idle loop is `wfi` (`machdep.cpu_idle_hlt=1`).
- Nothing to gain here.

### 1.15 Kernel debug options

- **Today:** `ARM64_RPI4` and the deployed `ARM64_RPI4_R6` build with
  `options INVARIANTS` (`sys/config/ARM64_RPI4:31`), as DragonFly's
  `X86_64_GENERIC` does. `R6` also has `DEBUG_PCTRACK`.
- **Gap:** 1–5% of kernel time *(est.)*. Worth one A/B on the Seafile bench
  (E10) before deciding. Keeping INVARIANTS is defensible while the port
  is young.

---

## 2. GENET v5 Ethernet

`sys/dev/netif/genet/if_genet.c` (1404 lines) against Linux `bcmgenet.c`
and FreeBSD `if_genet.c`:

| Feature | Hardware (source) | Linux | FreeBSD | **Ours** |
|---|---|---|---|---|
| RX checksum | `RBUF_CHK_CTRL.RXCHK_EN` and a 64 B RX status block carrying the raw sum and a `CKSUM_OK` flag (`bcmgenet.h:54-55,200-201`) | `NETIF_F_RXCSUM`, CHECKSUM_COMPLETE (`bcmgenet.c:2293`) | `IFCAP_RXCSUM(_IPV6)` → `CSUM_DATA_VALID\|CSUM_PSEUDO_HDR` (`if_genet.c:574,1432`) | **No** (`if_genet.c:36-37,796`: "no checksum offload, so the 64-byte status block is never enabled") |
| TX checksum | 64 B TX status block, `tx_csum_info` start/offset/UDP/LV (`bcmgenet.h:65-69`) | `NETIF_F_HW_CSUM` (`bcmgenet.c:2005-2035,4034`) | `CSUM_TCP\|CSUM_UDP` and IPv6 (`if_genet.c:307-310,1125-1146`) | **No** (`if_hwassist = 0`, `:406-408`) |
| Scatter-gather TX | yes | `NETIF_F_SG` | yes | Yes, 16 segments (`GENET_TX_MAXSEGS`) |
| TSO / LRO | none in hardware | software GSO/GRO | none | none |
| TX rings | 16 priority rings + default ring 16 | 4 priority (32 BDs each) + default | 1 | 1 (default ring, 256 BDs) |
| RX rings / RSS | 16 + default; steering only by the HFB filter (48 filters), **no RSS hash** | default only for v5 (`rx_queues = 0`, `bcmgenet.c:3803`) | 1 | 1. Correct: without RSS, extra rings can't spread load |
| Interrupt moderation | per ring: frame threshold + timeout | net_dim adaptive | none | Adaptive (`rx_coal_*`, fork `5ee4953031`). TX reaped without interrupts |
| DMA burst | `SCB_BURST_SIZE` | 0x08 for BCM2711 (`bcmgenet.c:3956`) | 0x08 | 0x08 (`:693,727`). Matches |
| RX buffers | 2 KB | `RX_BUF_LENGTH 2048` | MCLBYTES | MCLBYTES, ring-wide 256. Fine |
| Jumbo frames | MAC can count larger frames, but RX buffers are 2 KB | MTU 1500 only (`ENET_MAX_MTU_SIZE`) | no | no. Not worth it: LAN clients and the VM bridge are 1500 |
| Flow control | UMAC pause, `CMD_RX/TX_PAUSE_IGNORE` | on and autonegotiated by default (`bcmgenet.c:4021-4023`) | — | **not advertised** (no `IFM_FLOW`/pause handling) |
| EEE | MAC LPI + PHY | off unless ethtool (`bcmgenet.c:1336`) | — | not touched. PHY default unknown (E11) |
| MIB / drop counters | RBUF overflow, `DMA_P_INDEX_DISCARD_CNT` (`bcmgenet.h:341`) | exported | partly | **not read**. `prod & GENET_DMA_PROD_CONS_MASK` discards the discard count |

**Per-packet costs in our driver that the hardware can remove:**
1. **TX edge bounce (§1.9 gap 1).**
   - The TX tag (`:524-529`, alignment 1) gets `BUS_DMA_BOUNCE_EDGE`.
     `genet_encap()` loads with `bus_dmamap_load_mbuf_defrag` (`:1059`).
   - A header mbuf at an IP offset and a cluster slice at an arbitrary
     socket-buffer offset both fail the 64 B test. Each piece, up to a
     page, is copied into a bounce page.
   - In practice, every transmitted byte is memcpy'd one extra time, plus
     bounce-page allocation and freeing under the zone's lock. If the pool
     runs dry, the `NOWAIT` load fails and the packet is dropped.
   - **Expected:** 5–10% of a core at 110 MB/s egress *(est.)*, more
     counting cache pollution. This hits every Seafile download.
   - **Fix:** the write-only load flag. **Effort:** small.
2. **No status block:**
   - RX reads each descriptor's status over MMIO (`RD4(...RX_DESC_STATUS)`,
     `:943`). A device register read is about 0.2–0.5 µs *(est.)*: 2–4% of
     a core at 80k packets/s.
   - With the 64 B RX status block (as FreeBSD does at `if_genet.c:1396`),
     length, flags and checksum arrive in the buffer the CPU is about to
     read anyway.
   - TX checksum insertion needs a 64 B prepend (headroom or one extra
     mbuf) per packet.
3. **RX consumer index:** written once per packet (`:970`), each write
   behind a `dmb oshst`. Write it once per `rxeof` batch. **Effort:**
   trivial.
4. **Checksum work saved:**
   - RX: host-terminated TCP skips `in_cksum`. Forwarded VM traffic gets a
     *verified* flag to hand the guest (§7).
   - TX: host-terminated sends skip `in_cksum`.
   - For VM egress, deferring the guest's `NEEDS_CSUM`/TSO sums to the NIC
     requires pf's NAT to adjust partial (pseudo-header) checksums.
     DragonFly's pf (OpenBSD 4.x lineage) only handles full checksums in
     `pf_change_a`, so either pf learns `CSUM_DELAY_DATA` (as FreeBSD's
     did) or VM egress keeps software sums (then §1.4 matters).

- **Expected (offloads together):** 5–8% of a core at line rate on the
  host, plus the guest savings in §7 *(est.)*. **Effort:** medium (status
  block layout, ifcaps and ioctl toggles, prepend logic; FreeBSD's code is
  a direct reference). **Risk:** low–medium. GENET on BCM2711 has no known
  checksum errata in Linux; test fragments, IPv6 and VLANs.
- **Flow control:** advertise symmetric pause (`MIIF_DOPAUSE` in brgphy,
  and set the UMAC pause-ignore bits from the resolved media). This helps
  bursty RX into a busy Pi and costs nothing. **Effort:** small.
- **Counters:** export the RDMA discard count and the MIB RX overflow
  counters as sysctls. You can't tune what you can't see. **Effort:**
  trivial.

---

## 3. USB: VL805 xHCI and UAS

| Item | Hardware | Today | Evidence |
|---|---|---|---|
| 64-bit DMA, 8 GB | yes | Yes, inbound window at PCI `0x4_0000_0000` (fork `e549807279`). Only edge bounces remain | Progress 9a; `hw.busdma.zone0` |
| Streams | VL805 MaxPSA 32 streams; the JMS578 offers 32 | 8 stream queues per endpoint (`USB_MAX_EP_STREAMS 8`, `usb_dragonfly.h:76`; `XHCI_MAX_STREAMS 8`, `xhci.h:37-39`), so **7 UAS tags** | dmesg `uas0: 7 tags`, `xhci0: ... 32 streams` |
| IMOD | per interrupter | 40 µs (`dev.xhci.0.imod: 160`, fork `7d0304c631`) | sysctl; Progress 6e measured 125 → 40 µs as 10.9 → 24.9 MB/s at 4K QD1 |
| Event ring | 1 segment | 208 TRBs (`XHCI_MAX_EVENTS 16*13`), 1 interrupter | `xhci.h:33-35`. Enough for 4 disks × 7 tags |
| MSI | VL805: MSI, 4 vectors | INTx (no brcmstb MSI) | §1.13 |
| Completion processing | — | One `usbus0` non-Giant callback thread for the whole bus, then `swi_cambio` | `usb_transfer.c:1020`. Progress 6e: usbus0 at 57% of a CPU at 240 MB/s (that included bounce copies, now gone) |
| UAS overlap | JMS578 fw 2.14 behind the VL805: a read > 8 KB overlapping another read stalls the data-in stream | `in_overlap = out_overlap = 8192`, learned per device | `uas.c:98`; Progress 6f |
| Write cache / FLUSH | on / honoured | `sync_cache=1`; SYNCHRONIZE CACHE reaches the SSD (timed) | Progress 6f |
| UNMAP | bridge passes it | `delete_method: UNMAP`, `lbp_flags: 63` (fork `c952526878`) | sysctl |
| FUA | unknown through the JMS578 | Not used. hammer2 orders with FLUSH, so FUA would save little | — |
| MAXPHYS | — | 1 MB (fork `f34976c0cf`) | Progress 6e: per-byte, not per-command cost |

**Gaps:**
1. **Queue depth 7 → 31.**
   - Raise `USB_MAX_EP_STREAMS` to 32 (xhci's stream-context arrays and
     `XHCI_MAX_STREAMS_LOG` follow; about 32 × 16 B per endpoint, plus
     per-stream rings).
   - Writes overlap at any size, and reads up to 8 KB overlap fine. So
     deeper queues help random 4–8 KB I/O and writes.
   - Measured scaling so far: 4K QD1 → QD8 went 4550 → 11.7k IOPS
     (Progress 6f).
   - **Expected:** 1.3–2x small random IOPS per disk *(est.)*.
     **Effort:** medium. **Risk:** medium (xhci stream code, which needed
     three fixes in Progress 6f).
2. **The 8 KB overlap rule.** It serialises 64 KB hammer2 reads per disk
   when two land together. RAID6 spreads columns, so this matters most for
   single-file random reads. Options, cheapest first:
   - (a) **JMS578 firmware.** Sabrent ships fw 2.14. JMicron has newer
     JMS578 builds; vendors distribute them with a Windows updater, and
     the Pi community's UAS fixes often came from such updates. Flash one
     enclosure, retest with `in_overlap=-1` (E8).
   - (b) **Locate the fault.** Run the same enclosure on an x86 Linux xHCI
     with overlapping 64 KB reads (`fio --iodepth=8 --bs=64k`). If it
     stalls there too, it is the bridge. If not, it is the VL805 (check
     its firmware version, E8).
   - (c) **Split reads.** Send a > 8 KB read as several ≤ 8 KB READs that
     overlap. Measured 8K QD8 = 90 MB/s against 1M QD1 = 226–256 MB/s, so
     this only wins on mixed random loads, not sequential ones. Not
     recommended unless (a) and (b) fail.
3. **One completion thread.**
   - Callbacks for all 4 disks run in `usbus0`, which also does the
     POSTREAD cache maintenance for every transfer. That caps the whole
     array's completion rate at one core.
   - Before changing anything, measure its share with bounces gone (E13).
   - If it is > 50% of a core at 4-disk throughput, run the cache
     maintenance in the submitting or consuming context, or give bulk
     endpoints their own callback process.
   - FreeBSD later split the USB processes by transfer type, for the same
     reason.
4. **MSI:** see §1.13. Low gain.

---

## 4. PCIe (brcmstb)

`pciconf -lvc` and register reads on the Pi:

| Item | Value | Comment |
|---|---|---|
| Link | 5.0 GT/s x1 (`LnkSta 0x1012`) | Max for the VL805 |
| MPS | 128 on both RC and VL805 (RC supports 512, VL805 256) | Linux also leaves 128. BCM2711's internal SCB burst must be 128 B (Linux commit `20b1d6ba606c`), so 256 is unlikely to help and may not be safe. Low priority (E6b) |
| MRRS | 512 (VL805 `DevCtl 0x2810`) | Fine |
| Relaxed ordering / no-snoop | enabled on the VL805 | Harmless |
| ASPM | disabled (L0s/L1 capable) | Right for throughput. `HARD_DEBUG_CLKREQ` set, `L1SS` only with `brcm,enable-l1ss` (`pci_brcmstb.c:445-447`) |
| `MISC_CTRL` | `SCB_ACCESS_EN \| CFG_READ_UR_MODE`, burst 128 (`MISC_CTRL_VALUE`, `pci_brcmstb.c:117,291`) | **Missing `RCB_MPS_MODE` (bit 10) and `RCB_64B_MODE` (bit 7)**, which Linux sets (`pcie-brcmstb.c:1083-1092`, commit `602fb860945f`: "data for PCIe read requests up to the size of the MPS are returned in one completion") |
| MSI | not implemented | §1.13 |

- **RCB bits:**
  - The VL805 *reads* host memory for every USB OUT transfer, which means
    every disk write.
  - Without `RCB_MPS_MODE`, the RC may return 128 B read requests as two
    64 B completions. Completion TLP overhead (about 20–24 B each) on a
    500 MB/s link then costs about 10–15% of write bandwidth *(est.)*.
  - Writes looked drive-bound at 207 MB/s for 4 disks (Progress 9a, BX500s
    included). RAID6 writes are 2x data, so any OUT headroom counts.
  - **Effort:** trivial. **Risk:** low (Linux default since 6.2). Measure
    raw 4-disk writes on the 850 EVOs before and after (E6).

---

## 5. SD card (EMMC2)

| Item | Hardware | Today | Evidence |
|---|---|---|---|
| Bus mode | SDHCI 3.0. UHS-I SDR50/DDR50/SDR104 need 1.8 V I/O; the Pi 4 switches it with a GPIO on the firmware's expander | High Speed, 50 MHz, 3.3 V. UHS caps masked (`sdhci_fdt_bcm.c:42,292`) | dmesg `mmcsd0: 29GB <SDHC> at mmc0 50MHz/4bit` |
| DMA | SDMA and ADMA2 (Linux bcm2711 uses ADMA2: no `BROKEN_ADMA` quirk, `sdhci-iproc.c:288-296`) | **SDMA**: ADMA2 only for whitelisted hosts (`sdhci.c:772-776`) | — |
| SDMA path | — | Every 4 KB: `memcpy` into or out of a 4 KB `bus_dmamem` bounce buffer, which on arm64 is **Normal non-cacheable**, then a DMA-boundary interrupt (`sdhci.c:1363-1371`, `DMA_BOUNDARY 0` in `sdhci.h:32`) | 42 sdhci interrupts/s idle under the suite |

- **Gaps:**
  1. ADMA2. Set `SDHCI_QUIRK_WHITELIST_ADMA2` in `sdhci_fdt_bcm.c` after a
     test with `hw.sdhci.adma2_test=1`. That removes the uncached copy
     (reads from NC memory miss every time, about 100–300 MB/s on the A72
     *(est.)*) and the per-4 KB interrupt. **Effort:** small.
     **Risk:** low–medium (the 32-bit-only register access shim).
  2. UHS-I (DDR50, or SDR104 with tuning):
     - Drive the 1.8 V switch with the mailbox `SET_GPIO_STATE` on
       expander GPIO 4 (the `vdd-sd-io` regulator in the DT).
     - Raises the root fs from about 22 to 40–80 MB/s *(est.)*.
     - **Effort:** medium. **Risk:** medium (card compatibility; a failed
       switch needs a power cycle).
- The NAS data path doesn't touch the SD card. These help boot, `pkg`, the
  FlyNAS sqlite database and logs. **Priority: low–medium.**

---

## 6. Other engines on the SoC

- **System DMA (DMA4 "40-bit" channels).** Usable in principle for
  memcpy offload, but not worth it:
  - Full-page bounces are gone.
  - The engine needs cache maintenance on both buffers plus a
    completion interrupt, and its throughput is in the same range as one
    A72 core.
  - A copy that needs the result now gains nothing.
- **V3D GPU.** Not worth it. There is no compute API in our stack, the
  data is far from the hot paths, and the GPU shares DRAM bandwidth.
- **RNG200:** used (`dev/misc/bcmrng/bcmrng.c`, 10 Hz harvest into
  `add_buffer_randomness_src`).
- **Thermal sensor:** used (`bcmtemp0`, `hw.sensors`).
- **Watchdog:** used (`bcmwd0`, the 15 s auto-reset in the kernel).
- **Firmware throttling flags:** used (`bcmmbox0` indicators).
- **Hardware video codecs and the ISP:** irrelevant to a NAS.

---

## 7. Virtualization (NVMM, in-kernel virtio)

| Item | Today | Evidence |
|---|---|---|
| vGIC (GICv2 virtual CPU interface) | Stage B: guest GICC on GICV, no IAR/EOI exits | hypervisor.md §3.5; rr 313 → 275 µs |
| virtio ring features | `VERSION_1`, `EVENT_IDX`, `INDIRECT_DESC` | `nvmm_aarch64_vio.c:3633` |
| net host offloads | `CSUM`, `HOST_TSO4/6`, `MRG_RXBUF` | `:3633-3636`. Seafile 29 → 37 MB/s (§3.7) |
| net guest offloads | **No `GUEST_CSUM`, no `GUEST_TSO4/6`** | §3.7 "RX offloads (GUEST_CSUM/TSO) are not done" |
| net multiqueue | **No** (`vd->nq = 2`: one RX/TX pair) | `:3627` |
| blk | 16 kthreads, `VOP_READ`/`VOP_WRITE` on DMAP iovecs, no bounce copy | §3.7 |
| Copies | Kernel `memcpy` (`ldp`/`stp`) into mbufs (TX) and guest buffers (RX), `m_copydata`/`m_copyback` (`:892-904`) | NEON would not copy faster on the A72 (§1.2) |
| Stage-2 page size | 4 KB | §1.11 |
| Guest PMU | not exposed | — |

**Gaps:**
1. **`VIRTIO_NET_F_GUEST_CSUM` with `DATA_VALID`.**
   - Once GENET verifies RX checksums (§2), packets forwarded to a VM
     carry `CSUM_DATA_VALID`. pf's incremental NAT updates keep them
     valid.
   - Set `VIRTIO_NET_HDR_F_DATA_VALID` in the RX header, and the guest
     skips its checksum on every upload byte.
   - Today the guest sums everything (part of ksoftirqd's 55% of a vCPU
     at 44 MB/s).
   - **Effort:** small, once §2 exists. **Risk:** low.
2. **`GUEST_TSO4/6` (host-side receive coalescing).**
   - Merge in-order TCP segments of one flow from the tap queue into one
     GSO frame (`VIRTIO_NET_HDR_GSO_TCPV4`) before the copy into the
     guest. The guest then handles about 1/30 the packets on uploads.
   - The Linux guest does GRO already, but GRO itself is per-packet work.
     The descriptor, interrupt and copy-setup costs per packet would go
     too.
   - **Expected:** a large share of the guest's RX softirq on uploads
     *(est.)*. **Effort:** medium–high. **Risk:** medium (flow ordering,
     PSH/FIN handling).
3. **Multiqueue (`VIRTIO_NET_F_MQ`, 2–4 pairs).** Spreads guest RX
   processing over vCPUs (today one guest CPU runs all of it). The host
   side needs a queue chosen by flow hash. **Effort:** medium.
4. **Stage-2 2 MB blocks:** §1.11.
5. **Zero-copy guest TX.** Hand held guest pages to the stack as external
   mbufs, instead of copying in `vio_xfer`. It removes one copy of all VM
   egress. **Effort:** high (page lifetime against guest reuse, which
   needs used-ring completion only after the mbuf is freed). Defer until
   §2 and §1.9 are done and a profile shows the copy.

---

## 8. Top 10, ranked by gain/effort

Items 1-5, 7 and 8 are done and deployed (Pi kernel #26, 2026-11-27).
Item 9's code is in, but the depth stays 7. Results are in §11.

| # | Change | Gain | Effort | Risk |
|---|---|---|---|---|
| 1 | **No edge bounce for device-read-only DMA** (a `BUS_DMA_WRITE`-style flag; genet TX, xhci OUT, UAS/umass command IUs) | Removes one memcpy of all host and VM egress plus bounce bookkeeping: 5–10% of a core at line rate *(est.)*. Count with `edge_bounces` (E1) | small | low |
| 2 | **GENET status block: RX checksum, TX checksum, status from memory, batched CONS write** | 5–8% of a core on the host at line rate *(est.)*. Enables #6 | medium | low–med |
| 3 | **libc aarch64 string routines** from ARM optimized-routines (as FreeBSD 14) | 2–5x for copies and string scans in all host userland *(est.)*; the system share needs E3 | small | low |
| 4 | **`in_cksum` in assembly** (`ldp` + `adcs`, NEON for big buffers) | 2–4x checksum speed; VM egress stays software-summed until pf handles partial checksums *(est.)* | small | low |
| 5 | **PCIe `RCB_MPS_MODE` + `RCB_64B_MODE`** (Linux parity) | 0–15% on USB write bandwidth *(est.)*; one register | trivial | low |
| 6 | **virtio-net `GUEST_CSUM` / `DATA_VALID`** (after #2) | Guest skips the checksum on all VM RX (uploads) *(est.)* | small | low |
| 7 | **busdma: one `dsb sy` per sync, cached line size** | A few % of cache-maintenance time, which was 16% of a disk-read profile *(est.)* | trivial | low |
| 8 | **Hardware CRC32C in `iscsi_crc32`, `-mcpu=cortex-a72` for kernel/world/runtime, `setcomp none` on the VM directory** | Metadata CRC 3–8x; optional crc32 data check at about 1/4 of XXH64's cost; 1–3% from tuning; no wasted LZ4 on compressed VM data *(est.)* | small | low |
| 9 | **UAS queue depth 7 → 31** (`USB_MAX_EP_STREAMS` 32) | 1.3–2x 4–8K random IOPS and deeper write queues *(est.)* | medium | medium |
| 10 | **Stage-2 2 MB blocks for guest RAM** | 5–15% of guest CPU, where Seafile actually runs *(est.)* | medium–high | medium |

**Outside the code:** an official 3 A supply plus a heatsink allows 1500
MHz (+25%), and `arm_boost=1` allows 1800 MHz (+50%). That is more than
the whole list above, but it is the user's decision (they said no on
2026-10-14).

**Next after the top 10, roughly in order:**
- `GUEST_TSO` coalescing (§7.2) and virtio-net MQ (§7.3);
- SD ADMA2 (§5.1);
- GENET pause frames and drop counters (§2);
- a PMU driver (§1.12);
- `copyout` with `ldp`/`stp` (§1.2, after E4);
- a NEON ChaCha20 in libcrypto for ssh (§1.6);
- brcmstb MSI (§1.13);
- relaxed atomics at proven sites (§1.8, after E9);
- UHS-I SD (§5.2);
- an INVARIANTS A/B (§1.15);
- lazy FPU (§1.10).

**Not worth doing:** DMA4 memcpy offload, V3D compute, jumbo frames, more
GENET rings (there is no RSS), NEON kernel `memcpy`, PCIe MPS 256, and
DVFS governors.

---

## 9. Measurement plan

All of these need the Pi lock (`mkdir /root/PI-LOCK`). For profiles, use
the `ARM64_RPI4_PROF` (or `R6`) kernel's `kern.pctrack`. Each experiment
should record `vmstat -i`, `top -SH` and the relevant sysctl deltas.

| ID | Question | Method | Decides |
|---|---|---|---|
| E1 | How much does TX edge bouncing cost? | iperf3 from the Pi to the host (TX) and back (RX), 30 s each. Record `hw.busdma.edge_bounces`/`zone0.total_bounced` deltas and the CPU of genet's cpu. pctrack share of `bcopy`, `add_bounce_page` and `in_cksum`. Repeat after #1 | #1, #2, #4 |
| E2 | Host versus guest CPU under Seafile | `prof.sh NAME` (10 clients, 120 s) on the PROF kernel. Host pctrack by function, and `top -SH` for vCPU threads against kernel threads (genet, usbus0, swi_cambio, vio workers). Pin the genet irq off the busiest vCPU's core (`hw.gic.irq.N.cpu`) as a variant | Priority of #6, #10 and §7; irq pinning |
| E3 | libc string speed | A userland microbenchmark on the Pi: memcpy at 16 B–1 MB, aligned and every misalignment mod 16; strlen; memcmp. Stock libc against an optimized-routines build linked statically | #3 |
| E4 | copyout: `ldtr` against `ldp` | Kernel test sysctl (as `copytest.exp`): copyout of 64 KB from a cached and an uncached (just-invalidated) kernel buffer, 10^5 times. Compare the current routine with an `ldp`/`stp` variant | §1.2 |
| E5 | Hash throughput | Userland on the Pi: XXH64 (hammer2's `xxhash.c`), slicing-by-8 `icrc32`, `__crc32cd` with 3 streams, XXH3 NEON; 64 KB blocks, warm and cold | #8, §1.5 (c) |
| E6 | PCIe RCB bits | Raw `dd` 1M writes, 4 GB each to the s9 scratch slices of all 4 disks at once, 3 runs. Then the same with `MISC_CTRL \|= 0x480` (a loader tunable in `pci_brcmstb`). Also single-disk writes on an 850 EVO (not drive-bound) | #5 |
| E6b | MPS 256 (optional, risky) | As E6, with DevCtl MPS = 256 on both ends. Check integrity with `dmatest.sh` | §4 |
| E7 | UAS queue depth | fio randread/randwrite 4K and 8K at QD 1/8/16/31 per disk, 60 s; 7 tags against 31 | #9 |
| E8 | The 8 KB overlap | (a) Record the VL805 firmware version (rpi-eeprom version via the firmware, or the VL805 xHCI vendor register if exposed). (b) One JMS578 on an x86 Linux xHCI with `fio --bs=64k --iodepth=8 --rw=randread`. (c) Flash a newer JMS578 firmware on one enclosure, then `in_overlap=-1` with the Progress 6f storm test | §3.2 |
| E9 | Barrier cost | `smp_stress.c` spinlock and refcount loops, and a `cp -r` from tmpfs to hammer2 with pctrack. Count the share at `dmb ish` sites. A/B with a kernel where `atomic_fetchadd_*` and spinlock release use `_rel` without the trailing DMB | §1.8 |
| E10 | INVARIANTS cost | Seafile bench on `ARM64_RPI4_R6` with and without `options INVARIANTS` | §1.15 |
| E11 | EEE state | Read PHY MMD 7.60/7.61 (EEE advertisement and partner) through brgphy, or a DDB MDIO read. If EEE is active, compare rr latency with it off | §2 |
| E12 | GENET drops | Export the discard count and MIB overflow counters, then run E1 and E2 | §2 counters, pause frames |
| E13 | usbus0 load | 4-disk raw 1M reads (s9 slices) for 60 s: `top -SH` for usbus0, swi_cambio and the xhci ithread; pctrack inside usbus0 | §3.3 |
| E14 | Stage-2 TLB pressure | After a PMU driver (§1.12): `L2D_TLB_REFILL` and `MEM_ACCESS` per second on the vCPU cores during the Seafile bench | #10 |

---

## 10. Sources

- **Linux v6.12** (raw.githubusercontent.com/torvalds/linux/v6.12):
  - `drivers/net/ethernet/broadcom/genet/bcmgenet.[ch]`: feature flags
    `:4034-4036`; status block `bcmgenet.h:54-69`; BCM2711 burst `:3956`;
    v5 queue parameters `:3800-3818`; pause defaults `:4021-4023`.
  - `drivers/pci/controller/pcie-brcmstb.c`: `:1068-1092`, and commits
    `602fb860945f` (RCB bits) and `20b1d6ba606c` (2711 burst 128 B).
  - `drivers/mmc/host/sdhci-iproc.c:288-296` (BCM2711 data: no
    ADMA/DMA-broken quirks).
- **FreeBSD main:** `sys/arm64/broadcom/genet/if_genet.c` (checksum offload
  `:307-310,565-591,1125-1146,1396-1434`).
- **ARM optimized-routines:** github.com/ARM-software/optimized-routines.
- **Earlier measurements in this repo:**
  - `docs/dfly-arm.md`: Progress 6e (IMOD, profile, bounces), 6f (UAS),
    9a (8 GB window).
  - `docs/hypervisor.md`: §3.7, network latency and throughput, Stage B.
  - hammer2-raid6 `docs/encryption.md`: §6.6–6.7.
- **Pi observations 2026-11-27 (kernel #17, read-only):**
  - `pciconf -lvc` and `pciconf -r` at 0xc8–0xd4 (VL805) and 0xb0–0xbc
    (RC);
  - `sysctl hw.busdma`, `dev.genet`, `dev.uas`, `hw.usb`, `kern.cam.da.0`,
    `hw.sensors`, `vfs.hammer2`;
  - `vmstat -i`, `dmesg`, and the bounce and interrupt rates over 10 s.

---

## 11. Results (2026-11-27, Pi kernel #26)

Fork commits:

| Commit | Items |
|---|---|
| `cf73d9086b` | 1, 7: busdma `BUS_DMA_WRITE` and dc loops |
| `7aacd45ec1` | 2: genet |
| `b83f7f3c7f` | 4: `asm_ones32` |
| `09715f3736` | 5: RCB |
| `0a7e92473e` | 8: `-mcpu`, CRC32C |
| `8574ddddae` | 9: uas `max_tags` |

The libc work (item 3) is fork `eee41b1994` and `b720a27047`, from the
hwperf-libc agent.

Scripts are in `tools/hwperf/` (README there). The baseline is kernel #17
(`kernel8-good.img`). The FAT holds #26 as `kernel8.img` and #17 as
`kernel8-prev.img`. CPU is whole-Pi `kern.cp_time` busy over 4 cores,
with the seafpi VM idle (under 10%). Network CPU varies by ±4 points
between runs.

| # | Change | Before (#17) | After (#26) |
|---|---|---|---|
| 1 | `BUS_DMA_WRITE` (genet TX, USB OUT) | edge bounces: TX 185k/s, RX 18k/s; disk ~1000/s | TX 5/s, RX 5/s (the rest are USB IN loads, below) |
| 2 | genet status block, checksum offload, batched CONS | TX1 62% / RX1 46% CPU at 117 MB/s | TX1 38-42%, RX1 34-44%; TX x4 44% → 38%; RX x4 31% → 29-35%. rr p50 181 µs (179 before) |
| 3 | libc AOR string routines | stock libc | swapped (`/lib/libc.so.8`, md5 799f46…; stock saved as `/lib/libc.so.8.pre-aor`). The static nginx does not use it |
| 4 | `asm_ones32` | C loop | 2.7x (userland bench, same inputs) |
| 5 | PCIe RCB bits | 4 × 1M s9 writes 65 MB/s per disk | 65 MB/s per disk: no change, the shared link is the limit. Kept for Linux parity; `hw.bcm_pcib.rcb=0` turns it off |
| 7 | One dsb per sync, cached line size | 4K: 22.3-23.3k IOPS; 1M read 16-20% CPU | 22.3k IOPS; 15-19% CPU |
| 8 | CRC32C instructions, `-mcpu=cortex-a72+nocrypto` | table CRC32C | 11.5x CRC32C; `-mcpu` alone measured no change |
| 9 | uas `max_tags` / 31 tags | 7 tags | still 7 by default (see below) |

4K is 4 disks × 8 readers × 4K random reads on the s9 slices
(`ab.sh 7`). Its IOPS figures come in steps of about 4%, because the run
lasts a whole number of seconds.

**What the bisection found (kernels #18-#26).** #18 had every item, and
it lost 15-20% of 4K IOPS (17.6-19.7k) and nearly doubled 1M-read CPU
(27-32%). There were two causes:

- **Item 7 as first written.** The `dc` asm carried a `"memory"`
  clobber, so the compiler reloaded the global line size after every
  `dc`, and that load stalled behind the `dc`. Holding the line size in
  a local, with one empty clobber after the loop, fixed the CPU cost
  (#22: 15-20%).
- **`USB_MAX_EP_STREAMS` 32.** This cost about 12% of 4K IOPS: 19.7k on
  two boots of #22, against 21.3-22.3k on #25 and #26.
  `xhci_transfer_insert()` cleans the endpoint's whole TRB ring from the
  cache twice per transfer, and at 32 streams the ring is 2560 B instead
  of 640 B. That is the likely cause; it was not profiled.
  - 31 tags were stable: 0 resets on the Pi, with `max_tags=7` working
    as a fallback, and the QEMU usb-uas run passed.
  - 31 tags showed no gain at 8 readers per disk.
  - So the depth stays 7. The follow-up is a ranged flush of only the
    TRBs `xhci_transfer_insert` touches, then 32 again, measured at more
    than 8 readers per disk.

**Leftovers and findings:**
- **pf defeats TX checksum offload.** `pf_check_out` fills in every
  outbound checksum in software (`net/pf/pf_ioctl.c:3227-3229`). The Pi
  runs pf for the VM NAT, so TX packets are still summed on the CPU
  (`asm_ones32` is about 8% of a TX profile). Fixing this means teaching
  pf to keep `CSUM_TCP`/`CSUM_UDP` pending for packets it does not
  rewrite.
- **The remaining edge bounces are USB IN.** Each UAS status IU read is
  272 B in a buffer that shares its tail line, so it costs one bounce
  per I/O. Short 4 B IN loads also bounce. Padding the status buffer
  and its length to 64 B would remove the per-I/O bounce.
- **The uas tests were run with QD ≤ 8 per disk only.** QD 16 and 31
  were not measured.
- **One silent reset.** The Pi reset once, with no panic message,
  at the start of a 4-disk 4K run on test kernel #24. The log showed repeated
  under-voltage events around it. The rerun on the same kernel, and
  every other run, was clean, so this looks like a brownout, not a
  kernel bug (no serial capture).

**Verification on #26:**
- ssh works; FlyNAS returns 200.
- seafpi :20001 gives 302, and :21001/protocol-version gives 200.
- `/data/r6pi` is mounted.
- uas resets 0; `hw.usb.xhci.stream_resets` 0.
- `integ2s9.sh` passes: 16 of 16 copies match, 4 raw and 4 filesystem
  per disk on da0s9/da1s9.
- `/root/integ2.sh` itself was **not** run: it writes the whole of da0
  and da1, which now hold the live array.
- rr p50 181 µs; send 116.6 MB/s, get 117.1 MB/s.
- **x86_64 check: pending.** h2dev was not running. The MI changes are
  `sys/bus_dma.h`, `usb_busdma.c`, `uas.c`, `xhci.h` and `icrc32.c`. x86
  busdma ignores the new flag, and the CRC code is under `__aarch64__`.

## 12. Follow-ups (2026-11-27, Pi kernels #27 and #28)

Four follow-ups to §11, from the "hwperf2" agent: the nginx libc, xhci
ranged syncs with a retest of 31 UAS tags, pf and TX checksum offload,
and the UAS status buffer. #27 was a test kernel (`USB_MAX_EP_STREAMS`
32). **#28 is the result** (streams 8, everything else from #27) and is
`kernel8.img` and, since the suite passed, also `kernel8-good.img`;
`kernel8-prev.img` is #26 and #17 is kept as `kernel8-good-17.img`. Benchmarks ran on the s9 slices only.
`tools/hwperf/rio.c` is new: a random-I/O load generator (the Pi has no
fio), threads per device, a mix of block sizes and a write percentage.

**1. nginx and the AOR libc.** nginx links libc dynamically, so it has
used the AOR libc since the §11 swap; no relink was needed (§11's "the
static nginx does not use it" was wrong). Measured with the stock libc
through `LD_LIBRARY_PATH` against the AOR one: nginx CPU per MB −6% on
HTTPS upload (37.8 → 35.5 ms/MB) and −17% on download (11.5 → 9.5).
Details in `docs/drive.md` §6.3. The static `flynas-helper` and
`flcrypt` were relinked and deployed.

**2. xhci ranged TRB syncs.** New MI call `bus_dmamap_sync_range(tag,
map, off, len, op)` in `sys/bus_dma.h` (arm64 implements it in
`busdma_machdep.c`; elsewhere, and for maps with bounce pages or with
`hw.busdma.debug` set, it is the whole-map sync), and
`usb_pc_cpu_flush_range()` / `usb_pc_cpu_invalidate_range()`.
`xhci_transfer_insert()` now cleans only the link TRB it wrote in the
last TD and ring entries i..inext of the stream (at most 4 TRBs, which
never cross the stream's hard-coded link TRB, so ring wrap needs no
special case). `xhci_interrupt_poll()` invalidates the event TRBs one
64-byte group at a time as it reaches them, instead of the whole
event + command area per interrupt. `hw.usb.xhci.ranged_sync=0` brings
back the old whole-ring syncs, for A/B tests. mpt's private
`bus_dmamap_sync_range` macro was dropped for the MI one. Fork commits
`bc2e630a5c` (busdma, xhci), `5b5c263adf` + `ac54315eb9` (pf) and
`ad0e4bb2c7` (uas).

- **The ranged syncs did not recover the 32-stream 4K loss, so the
  §11 guess was wrong.** On #27 (32 streams), `ab.sh` 4K reads gave
  19.7-20.5k IOPS with ranged syncs on or off, at 7 or 31 tags, against
  22.3k on #26 and 23.3k on #28 (8 streams). CPU was the same (52-53%)
  either way. A pctrack profile shows the xhci syncs well under 2% of
  samples. Even at 7 tags, 32 streams cost 2-6% in `rio` 4K. The cause
  is still open; the stream context array (32 entries vs 8) on the
  VL805 is the next suspect, not CPU.
- **31 tags against 7 under heavy load (#27, 4 disks unless noted, 15 s
  each, IOPS / MB/s):**

| load | 7 tags | 31 tags |
|---|---|---|
| 4K random read, 16 threads per disk | 21.3k | 18.0k |
| 4K, 32 per disk | 21.9k | 17.4k |
| 4K, 64 per disk | 20.4k | 19.8k |
| 4K/64K mix, read, 32 per disk | 252 MB/s | 280 MB/s |
| 4K/64K mix, 30% writes, 32 per disk | 285 MB/s | 293 MB/s |
| 4K/64K mix, 30% writes, 64 per disk | 245 MB/s | 293 MB/s |
| 64K random read, 32 per disk | 310 MB/s | 328 MB/s |
| 4K, one disk, 32 threads | 16.8k | 18.1k |

  31 tags help the mixed and 64K loads (+3 to +20%) and a single busy
  disk, but lose 3-20% on 4-disk 4K reads. Not better everywhere, so
  **the default stays 7 and `USB_MAX_EP_STREAMS` stays 8** (#28).
  Stability at 31 tags was fine: 0 uas resets, 0 stream resets, and
  `integ2s9.sh` 16/16 on #27.
- **#28 (8 streams, 7 tags) against #26, same `rio` loads:** 4K
  22.7/23.5/22.8k against 22.1/22.0/21.8k; mixed read 278 against 285;
  mixed with writes 291/289 against 194/257 (the #26 write runs varied a
  lot); 64K 329 against 329; one disk 14.7k against 14.5k. The 4K gain
  is likely item 4.

**3. pf keeps TX checksum offload.** `pf_check_out()` no longer
computes every delayed TCP/UDP checksum in software. `ip_output()` runs
the pfil hooks before its own software fallback, so an unchanged packet
can keep `CSUM_DELAY_DATA` for the NIC (genet). For a rewritten packet
the field holds the uncomplemented pseudo-header sum, which pf's
incremental fixups would corrupt. So `pf_test()` saves the field and
the addresses before any rule runs, and on PASS writes back the saved
sum adjusted for the address change only (`pf_dcsum_restore`). Ports,
sequence numbers and options are in the part the NIC sums, so they
need no fixup. `pf_check_proto_cksum()` treats a
locally sent packet with a pending checksum as valid. VM traffic is
unaffected: nvmm's vio fills in guest checksums, so forwarded and NAT'd
packets never carry `CSUM_DELAY_DATA`. That is why no VM-NAT TX
measurement was made.

- TX profile (4 streams, Pi → host): `asm_ones32` + `in_cksum*` went
  from 9.4% of samples on #26 to 0 on #28.
- Whole-Pi CPU at 117 MB/s varies by ±5 points between runs. TX1: 39.6%
  on #26 (38-42% in §11); 29.5, 31.5, 38.4, 30.7 and one 44.6% on
  #27/#28. TX x4: 34.6% on #26; 33.6-37.0% on #27/#28. Host
  `TcpInCsumErrors` stayed 0.
- Verified on #27 and #28: :20001 302, :21001/protocol-version 200,
  a Seafile load through the rdr (4 clients, 30 s, 0 errors, 17 MB/s up
  and 23 MB/s down), and guest wget out over HTTP and HTTPS plus DNS
  through the NAT.

**4. UAS status buffer padded.** `UAS_STATUS_SIZE` went from 272 bytes
to 512 (the largest IU is still 272). kmalloc aligns power-of-two sizes
to themselves, so the buffer owns whole cache lines.
`hw.busdma.edge_bounces` during 4-disk 4K reads went from 22,272/s (one
272-byte bounce per I/O) on #26 to 3/s on #27/#28.

**Also seen:** `dev.bcmmbox.0.throttled` reads 0x50000 (under-voltage
and throttling since boot) right after every boot, and it did not
change during the 4-disk runs. No resets.

**Verification of #28.** ssh, FlyNAS 200, r6pi mounted, seafpi
autostart (:20001 302, :21001 200), 7 tags, 0 uas resets, net
116-117 MB/s, `integ2s9.sh` 16/16. RAID6 suite on the s1 slices:
**647 pass, 0 fail** (same as #17). Afterwards @VBLK was recreated and
restored from `/vm/r6pi-backup` (rsync `--checksum` compare: no
differences). The x86_64 `quickkernel` (X86_64_GENERIC, gcc 8) builds;
it needed `dc` zero-initialized in `pf_test()` for gcc 8's
maybe-uninitialized check (#28 itself has the uninitialized but
equivalent code). The x86 boot test was not run.
