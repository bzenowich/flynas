# Security plan: bringing DragonFly up to OpenBSD's level

Status: plan (2026-12-05). Nothing below is implemented yet.

Scope: our DragonFly fork (`../dragonfly`, branch `arm64`) as used by FlyNAS on the
Raspberry Pi 4 (arm64) and on h2dev (x86_64), and as a base for a DragonFly-based
firewall. **IPsec is out of scope**; WireGuard (`sys/net/wg`, already in the tree) is
the only VPN.

The goals, in the order the phases deliver them:

1. Exploit mitigations: address randomization, stack protection, enforced W^X,
   position-independent binaries, return-address protection, random relinking of
   the kernel and libc at boot, a hardened malloc, system calls only from libc,
   immutable memory regions.
2. pledge(2)/unveil(2), and every base daemon (plus FlyNAS's own) restructured
   around them.
3. A thorough security audit, running alongside every phase.
4. Modern CARP and pfsync (which requires a modern pf).
5. Routing daemons: what OpenBSD has that DragonFly lacks, and what to port.
6. Faster parallel forwarding, using FreeBSD's and Linux's designs.

---

## 1. Where DragonFly stands today

Checked in our fork's tree and on the Pi (2026-12-05) unless marked otherwise.

| Area | DragonFly today | OpenBSD (for comparison) |
|---|---|---|
| mmap randomization | `vm.randomize_mmap` exists, **defaults to 0** (`sys/vm/vm_map.c:147`); the Pi runs with 0 | On since 2003 |
| Stack base randomization | Random stack gap up to 1 KiB (`kern_exec.c`, `stackgap_random = 1024`) | Full stack randomization |
| PIE | **No**: base binaries are `ET_EXEC` (`file /bin/sh` on the Pi: "LSB executable"); `imgact_elf.c` has no load-base randomization; `share/mk` has no PIE knob | PIE by default, static-PIE for static binaries (since 5.3) |
| Stack protector | Compiler supports it; **not enabled by default** in `share/mk`; canary seeded from `/dev/urandom` in a libc constructor | `-fstack-protector-strong` everywhere, kernel included |
| W^X | NX page bit supported (`pmap_nx_enable`); W+X mappings **allowed** | Kernel refuses W+X unless the binary is marked `wxneeded` and the filesystem is mounted `wxallowed` |
| Return-address protection | None | RETGUARD (clang patch) on amd64/arm64, plus BTI/IBT where the CPU has it |
| Random relinking | None | Kernel (KARL), libc, libcrypto, ld.so, sshd relinked in random order at every boot |
| malloc | `nmalloc.c` (slab + per-thread magazines; `dmalloc.c` disabled because it leaked) | otto-malloc: randomized placement, guard pages, junk filling, canaries, delayed free |
| System-call origin | Unrestricted | Only from libc's/ld.so's text; since 7.5 each syscall number pinned to one address (`pinsyscalls`) |
| Immutable memory | None | `mimmutable(2)`; ld.so and the kernel mark text, RELRO, stack, etc. immutable |
| Sandboxing | jails, securelevel | pledge/unveil in nearly all base programs |
| pf | 2008-era OpenBSD import (copyrights end at 2008), per-CPU state trees, `pf_consistency_lock` | Current |
| CARP | `sys/netinet/ip_carp.c`, **FreeBSD 1.48 (2007)** | Current OpenBSD carp |
| pfsync | `sys/net/pf/if_pfsync.c`, tied to the 2008 pf | pfsync v6 (and the 7.x rewrite) |
| Routing | **Per-CPU replicated radix tables** (`rt_tables[MAXCPU][AF_MAX+1]`), no route priorities, no multiple routing tables; `ip_flow.c` fast-forward cache from FreeBSD 2001 | ART routing table, route priorities, rdomains/rtables, route labels |
| Routing/network daemons in base | `routed`, `route6d`, `rtadvd`, `rtsold`, `dhcpcd`, `dhclient`, `dntpd`, `ppp`, `ftp-proxy`, `authpf`, `pflogd`, `sshd` | bgpd, ospfd, ospf6d, ripd, eigrpd, ldpd, relayd, dhcpd, dhcrelay, rad, slaacd, unbound, unwind, nsd, ntpd, iked, ifstated, snmpd, rpki-client, sasyncd, npppd, ... |
| imsg framework | **No** (`lib/libutil` has none) | `libutil` imsg, used by every privsep daemon |
| TLS / SSH | LibreSSL **3.6.1** (old), OpenSSH **9.8** | Current LibreSSL / OpenSSH |
| IPsec | Removed (commit `755d70b8f2`) | Present (out of scope for us) |

**Hardware facts that shape the plan:**

- **Pi 4 (Cortex-A72) is ARMv8.0:** no pointer authentication (PAC), no branch target
  identification (BTI), no memory tagging (MTE). Return-address protection on the
  Pi must be done in software (RETGUARD-style or a shadow call stack).
- **x86_64 (h2dev and any x86 firewall):** recent Intel/AMD have CET (IBT and shadow
  stacks), worth supporting later; the QEMU CPU model decides what h2dev sees.

**Toolchain facts:**

- The x86 base world builds with **gcc 8/12** (`gnu/usr.bin/cc80`, `cc120`).
- Our arm64 world cross-builds with host **clang-18** and the repo's **lld**
  (`tools/lld`, built from source).
- OpenBSD's RETGUARD, `-fret-clean` and the pinsyscalls linker section are
  **OpenBSD patches to clang and lld**, not upstream features.

Decision: standardise the hardened world on **clang + lld**, with a small patch set
carried in our LLVM build (we already build lld; clang follows). gcc stays for x86
until clang builds the x86 world cleanly.

---

## 2. Principles

- **Measure everything on the Pi.**
  - **Benchmarks:** each mitigation lands with before/after numbers for nginx req/s,
    Drive upload ms/MB, the RAID6 suite time, and boot time. The Pi has 4 slow cores;
    a mitigation that costs 20% must be justified or made optional.
  - **Cooling first:** the Pi is thermally limited without cooling
    (`tools/psutest`, 2026-12-05). Benchmarks need it, or results drift with temperature.
- **On by default, with a documented escape hatch.** OpenBSD's lesson: an optional
  mitigation doesn't protect anyone. Escape hatches are per-binary ELF notes or
  per-mount flags, never global sysctls left off.
- **Port, don't reinvent.**
  - **Licenses:** OpenBSD code is ISC/BSD and fits.
  - **Adapt to DragonFly idiom:** LWKT tokens, per-CPU structures, the nlookup/namecache
    API, `sysmsg` syscalls. Follow DragonFly design, not OpenBSD's locking.
- **Upstream where we can.** Changes that are not arm64-specific go to DragonFly
  upstream as separate commits.
- **Every phase ends with:** `buildworld` for arm64 and x86, the RAID6 suite (A–N)
  on h2dev and the Pi, the FlyNAS UI suite, the QEMU/NVMM VM tests, and a written
  status here.

---

## 3. Phase overview

| Phase | Content | Depends on | Size |
|---|---|---|---|
| S0 | Baseline: threat model, regress harness, benchmarks, cooling | — | S |
| S1 | Address randomization + PIE + stack protector + FORTIFY + RELRO/BIND_NOW | S0 | M |
| S2 | W^X enforcement (user + kernel), `wxneeded`/`wxallowed`, MAP_STACK | S1 | M |
| S3 | Immutable memory (`mimmutable`) | S2 | M |
| S4 | Hardened malloc | S0 | M |
| S5 | System calls only from libc (`msyscall` then `pinsyscalls`) | S1, LLVM patches | M–L |
| S6 | Return-address protection (RETGUARD / shadow call stack / CET) | LLVM patches | L |
| S7 | Random relinking at boot (kernel, libc, ld.so, libcrypto, sshd) | S1 | M |
| S8 | pledge(2) + unveil(2) in the kernel | S0 | L |
| S9 | Base daemons + FlyNAS: privsep, imsg, pledge/unveil; LibreSSL/OpenSSH updates | S8 | L |
| S10 | pf modernization (prerequisite for pfsync) | S0 | XL |
| S11 | CARP + pfsync from current OpenBSD | S10 | L |
| S12 | Routing daemons and their kernel support | S9 (imsg), S10 | L |
| S13 | Parallel forwarding improvements | S10 | L |
| A | Security audit: continuous, prioritised by exposure | runs throughout | — |

**Ordering:**

- **Done first:** S1–S4 and S7 are mostly mechanical and give the biggest early gain.
- **Big kernel pieces:** S8 and S10 are the largest; they can run in parallel once
  S0 is done.
- **Firewall track:** S10 → S11 → S13 is the firewall track; S12 serves both firewalls and routers.

---

## 4. Exploit mitigations (S0–S7)

### S0. Baseline

- **Threat model** (one page):
  - **Attacker positions:** a LAN attacker, a WAN attacker (firewall role), a
    malicious Drive user (authenticated), a compromised app VM (escapes to the
    host via virtio/NVMM), physical access (out of scope beyond disk encryption,
    `docs/encryption.md`).
- **Regress harness:**
  - `tools/secregress/`: small C programs that must crash or fail under each
    mitigation (W+X mmap, syscall from the stack, write to RELRO, stack smash,
    double free, use after free, ...). They also confirm each mitigation stays on
    after every world build.
  - Modelled on OpenBSD's `regress/sys/kern/` and `regress/lib/libc/malloc`.
- **Benchmarks:** nginx (wrk/h2load from the host), `tools/drive/v1bench.py`,
  `openssl speed`, buildworld time, boot time.
- **Cooling:** add a heatsink/fan to the Pi first (see `tools/psutest`).

### S1. Address randomization, PIE, stack protector, FORTIFY, RELRO

**Kernel:**

- **mmap randomization:** set `vm.randomize_mmap=1` by default; review its
  algorithm (`vm_map.c:4386`) for entropy on arm64's 48-bit address space; add
  randomized placement for `MAP_FIXED`-less requests and shared libraries.
- **Stack:** raise the stack gap randomization from 1 KiB to page-granular
  (megabytes of entropy).
- **ELF load base:** randomize the load base of `ET_DYN` executables (PIE) and of
  the interpreter (ld-elf.so) in `imgact_elf.c`.
- **Kernel memory:** randomize kernel stack placement and KVA allocations where
  cheap; KASLR for the kernel image itself follows from S7 (relinking) plus a
  randomized load address on x86 (the Pi firmware loads at a fixed
  `kernel_address`, so on the Pi the relink order is the main source).

**Userland (`share/mk`, csu, rtld):**

- **PIE:** `-fPIE -pie` by default for executables; `-fPIC` already for libraries.
- **Static PIE:** for the static programs in `/bin`/`/sbin` (rescue, init); needs a
  self-relocating `crt0` (OpenBSD `rcrt0.o`).
- **Stack protector:**
  - `-fstack-protector-strong` everywhere: world, kernel, modules.
  - The canary seeded from the kernel: an ELF aux vector entry with random bytes
    (`AT_RANDOM`-style) or a `.openbsd.randomdata`-style section the kernel fills
    at exec. Today `lib/libc/secure/stack_protector.c` opens `/dev/urandom` in a
    constructor, which fails inside a chroot without `/dev` and falls back to a
    weak canary.
- **FORTIFY:** `-D_FORTIFY_SOURCE=2`. libc has no `__*_chk` functions today
  (only gcc's libssp provides them), so add them to libc plus the header
  wrappers (FreeBSD 14's `ssp/` headers are a good model).
- **RELRO and lazy binding:** `-Wl,-z,relro,-z,now` (full RELRO, no lazy binding).
- **Escape hatch:** `NOPIE`, `NOSSP` per Makefile, listed and justified here.

**FlyNAS runtime:** build OpenResty, LuaJIT, SQLite, argon2 with the same flags.

- **LuaJIT on arm64 caveat:** it uses `MAP_TRYFIXED` for its mcode area (needed
  for branch range, see the arm64 port notes). Randomization must keep a
  near-text placement available, or LuaJIT gets a hint address.
- **Test:** LuaJIT and QEMU must keep working with randomization on.

**Exit:** every base and FlyNAS binary is PIE with SSP, full RELRO and BIND_NOW
(checked by a `tools/secregress/check-elf.sh` scanner); mmap, stack and PIE bases
change on each run; Pi benchmarks within 3% (PIE on arm64 costs ~nothing; on x86
the old "PIE is slow" cost is gone with PC-relative addressing).

### S2. W^X enforcement

**Kernel:**

- **Policy:** `mmap`/`mprotect`/`minherit` refuse `PROT_WRITE|PROT_EXEC` together
  (`ENOTSUP`, plus a log line with the process name, as on OpenBSD).
- **Exemptions:** allowed only for processes whose ELF has the `wxneeded` note
  (`PT_NOTE`, our own vendor note, e.g. `DragonFly` `NT_WXNEEDED`) **and** whose
  executable lives on a filesystem mounted `wxallowed`.
- **Kernel's own mappings:** text RX, rodata R, data/bss RW+NX, module text RX
  after relocation, no RWX in the direct map. Check `pmap` on both arches;
  the arm64 port sets permissions in its own pmap code.
- **Stacks:** enforce `MAP_STACK` (DragonFly already has partial MAP_STACK
  handling in `vm_mmap.c`): on syscall entry and page fault, the stack pointer must
  point into a `MAP_STACK` region (OpenBSD's check), defeating stack pivots.
- **Signal trampoline:** on its own execute-only page.

**Userland audit for W+X users:**

| Program | Status |
|---|---|
| LuaJIT | Toggles mcode RW↔RX by default (no RWX), so it is compatible. Verify `LUAJIT_UNPROTECT_MCODE` stays undefined, and check FFI callbacks |
| QEMU TCG | Uses an RWX code buffer. Either `wxneeded` + mount `/usr/local` `wxallowed` (only on hosts that run TCG), or port QEMU's split-W^X mode (double mapping via a shared memory object) to DragonFly. NVMM guests don't need TCG |
| libffi closures | Use its double-mapping trampolines |

**Exit:** secregress W+X tests fail as intended; the RAID6 suite, the VM tests and the
UI suite pass; the list of `wxneeded` binaries is in this doc.

### S3. Immutable memory regions

- **Syscall:** `mimmutable(addr, len)`: a map entry flag; `mmap(MAP_FIXED)`,
  `mprotect`, `munmap`, `madvise(MADV_FREE/DONTNEED)` and `msync(MS_INVALIDATE)` on
  an immutable range fail with `EPERM`. Inherited across fork.
- **Kernel marks automatically:** the main program's text/rodata/RELRO after exec,
  the stack (the mapping itself), the signal trampoline, ld.so's own segments.
- **ld.so:** marks each library's text, rodata and RELRO immutable after
  relocation (and `dlopen`'d objects after their relocation); `dlclose` of
  immutable objects becomes a no-op unmap, as on OpenBSD.
- **libc:** malloc metadata pages can use `mimmutable` for the parts that never change.
- **DragonFly specifics:** `vm_map_entry` already has flag bits; the `vmspace`
  operations for virtual kernels (vkernel) and NVMM guest memory must keep working
  (guest memory is never immutable).

### S4. Hardened malloc

Port OpenBSD's **otto-malloc** (`lib/libc/stdlib/malloc.c`, ISC) as libc's malloc,
replacing `nmalloc.c`.

**Features we get:**

- **Randomized chunks:** random chunk placement within pages.
- **Guard pages:** for large allocations (option `G`).
- **Junk filling:** on free (default level 1), with checks on reuse.
- **Canaries:** chunk canaries (option `C`).
- **Delayed free:** a free list that catches double frees and use-after-free writes.
- **Free-time checks:** `freezero(3)`, and checks on `realloc` size.
- **Per-pool locking:** multiple pools for threads (OpenBSD has `mopts.malloc_mutexes`).

**DragonFly fit:**

- **Performance risk:** `nmalloc`'s per-thread magazines are faster for heavy
  multithreaded allocators.
  - Benchmark nginx, sqlite and buildworld on the Pi. OpenBSD's multi-pool
    malloc has closed most of the gap, but measure.
  - Keep `nmalloc` buildable as `libnmalloc` for one release.
- **Options:** `malloc.conf` / `MALLOC_OPTIONS` / `vm.malloc_conf` sysctl
  semantics as on OpenBSD.

**Not covered by libc malloc:**

- **LuaJIT** uses its own allocator (`lj_alloc.c`) and its own GC.
- **nginx** uses its own pools on top of malloc.
- **SQLite** can use malloc (default) — it gets the hardening.

For LuaJIT, evaluate building with `LUAJIT_USE_SYSMALLOC` (slower) in a debug
configuration only.

**Kernel malloc:** add similar hardening to `kmalloc` zones where cheap:

- random free-list order (FreeBSD's UMA and Linux SLAB freelist randomization);
- poisoning on free behind a sysctl;
- redzones in debug kernels.

### S5. System calls only from libc

**Step 1, region check (OpenBSD 6.5 `msyscall`, later folded into pinsyscalls):**

- ld.so registers libc's text range with the kernel (one call, then locked);
  static binaries register their own text.
- The syscall entry path (arm64 `svc` handler, x86 `syscall`) checks that the
  return address lies in a registered range; otherwise the process gets `SIGABRT`
  and a log line.

**Step 2, pinsyscalls (OpenBSD 7.5):**

- **What it pins:** each syscall number may be issued from exactly one address
  in libc.
- **How the table is made:** the linker (our lld, patched as OpenBSD does)
  emits a table section of `{offset, syscall number}`; the kernel loads it at
  exec (static binaries) or ld.so passes libc's table.
- **Exceptions:** `syscall(2)`/`__syscall` indirect calls are removed from libc
  (OpenBSD removed them in 7.5).
- **Hardware note:** cheap on the Pi: one table lookup per syscall, with the table
  cached in the process.

**Breakage:**

- **Go:** Go issues raw syscalls; OpenBSD made Go call libc. No Go in our base, but
  any Go package (dports) on the NAS breaks until its runtime uses libc.
- **LuaJIT FFI:** calls libc functions, so it's fine.
- **QEMU:** calls libc, so it's fine.
- **vkernel:** uses raw syscalls, so it needs an exemption or a libc path.

### S6. Return-address protection

| Platform | Approach |
|---|---|
| **arm64 Pi (ARMv8.0, no PAC)** | **Shadow call stack** (upstream clang `-fsanitize=shadow-call-stack`, reserves `x18`) for userland and kernel, or RETGUARD (OpenBSD's clang patch: XOR the return address with a per-function random cookie, check before `ret`). SCS is upstream (no patch to carry) but needs the shadow stack's address hidden (randomized, guard pages, never stored in memory); RETGUARD needs no runtime support but needs the patch and costs a bit more code |
| **arm64 with PAC/BTI** (Pi 5 / newer cores) | `-mbranch-protection=standard`: PAC on return addresses + BTI landing pads; kernel enables `SCTLR_EL1.EnIA/EnIB/BT` per process. Plan the kernel support so it switches on when the CPU reports PAC/BTI (`ID_AA64ISAR1_EL1`, `ID_AA64PFR1_EL1`) |
| **x86_64** | RETGUARD with clang, or CET shadow stacks (kernel support: `XSAVES` of CET state, shadow stack allocation on thread create, `WRSS` restrictions) plus IBT (`-fcf-protection=full`, `ENDBR64` landing pads, kernel `S_CET`) |

**Recommendation:** RETGUARD on both arches first (one mechanism, matches OpenBSD,
no runtime ABI change). Add PAC/BTI and CET when hardware we target has them.
Also `-fret-clean` (OpenBSD: clear the return address slot after use) is a cheap
add-on to the same patch set.

**Toolchain work:** carry OpenBSD's LLVM patches for RETGUARD (`X86ReturnProtector*`,
`AArch64ReturnProtector*` passes), `-fret-clean` and the pinsyscalls section in our
LLVM build under `tools/`. The patch set is small (a few thousand lines) but
building clang on the host is a long, hot job: schedule it under the build lock,
`-j2`, overnight.

### S7. Random relinking at boot

OpenBSD relinks the kernel (KARL), libc, libcrypto, ld.so and sshd in random object
order at every boot, so every machine (and every boot) has a different layout.

**Kernel (KARL):**

- Install the kernel's object files and a link script to `/usr/share/relink/kernel/`;
  after boot, `rc` runs `reorder_kernel` in the background: shuffle the object order
  (`gap.o` with a random-sized gap first), link, check, install as the next kernel.
- **On the Pi:** the next kernel goes to the FAT boot slice as `kernel8.img`, keeping
  `kernel8-good.img` untouched as the fallback (our existing promote/rollback
  scheme, see the Pi notes).
  - **Danger:** the Pi has no automatic fallback (an early-attach panic = SD-card
    swap), so the relink must verify the image (symbol check, size sanity, a
    hash of the unordered sections) before replacing the boot kernel.
  - **Watchdog plan:** pair it with a firmware `tryboot`-style one-shot boot or a
    watchdog fallback (the Pi firmware supports `tryboot`).
- **Cost:** linking the kernel on the Pi takes tens of seconds of CPU at boot
  (background, low priority). Measure.

**libc, ld.so, libcrypto, sshd:**

- Ship `.a` archives plus a relink script under `/usr/share/relink/`; relink at
  boot in random order.
- **Prerequisites:**
  - **Linker on the target:** `/usr/bin/ld` exists on the Pi (an objformat
    wrapper); confirm the real linker (binutils/lld) is installed in the arm64
    world.
  - **Pinsyscalls:** S5's table must be regenerated by the relink.

**Kernel modules:** unaffected (relocated at load).

---

## 5. pledge(2) and unveil(2) (S8)

### Kernel design

**pledge(promises, execpromises):**

- **Promise state:** per-process bitmask (`p_pledge`, `p_execpledge`) stored in
  `struct proc`; applies to all LWPs of the process; can only shrink.
- **Syscall table:** each entry in `syscalls.master` gets a promise mask
  (`PLEDGE_STDIO`, `PLEDGE_RPATH`, ...); `makesyscalls.sh` emits the
  table. The check is in the common syscall dispatch (both arches), one AND per
  syscall.
- **Argument checks:**
  - **Where:** the hard part, done where the arguments are understood: `namei`/`nlookup`
    (path promises), `socket`/`connect`/`bind` (`inet`, `unix`, `dns`), `ioctl`
    (whitelist per promise: `tty`, `bpf`, `pf`, `audio`, ...), `sysctl` (whitelist of
    MIBs per promise), `fcntl`, `mmap`/`mprotect` (`prot_exec`), `kill`
    (self/process group only without `proc`), `setuid` family (`id`), `chown` (`chown`),
    `flock`, `tmppath`, `sendfd`/`recvfd` (via SCM_RIGHTS checks), `vminfo`, `ps`.
  - **DragonFly-specific checks:** `sysctl` reads used by DragonFly's `libc`/`libkvm`
    (e.g. `getloadavg`, `sysconf`) must be in the `stdio` whitelist. Build that list
    from a trace of real programs, not by guesswork.
- **Violation:** `SIGABRT` with a core dump and a log line naming the syscall (OpenBSD's
  `pledge "rpath", syscall 5` messages); an optional `kern.pledge_error` mode
  that returns `ENOSYS` instead (for porting).
- **execpromises:** applied after a successful `execve`.

**unveil(path, permissions):**

- **Semantics:** OpenBSD's. The first call hides the whole filesystem except unveiled
  paths; `unveil(NULL, NULL)` locks; permissions `r`, `w`, `x`, `c`; applies to
  path-based syscalls, not to already-open descriptors.
- **DragonFly advantage:** the namecache is topology-preserving (`nchandle` =
  mount + namecache entry, parents always resident). OpenBSD's unveil is
  vnode-based and walks parents at lookup time with special cases for `..`. In
  DragonFly, store unveil entries as held `nchandle`s per process, and check during
  `nlookup` by walking up the namecache parent chain (always valid) to the nearest
  unveiled ancestor. That is simpler and more robust than OpenBSD's approach.
- **Mount points, symlinks, `..`, `chroot`, jails:** define behaviour with
  regress tests copied from OpenBSD's `regress/sys/kern/unveil`.
- **NFS / FUSE / devfs:** covered by the namecache path; devfs nodes need explicit
  unveils (`/dev/null` is implied by `stdio`, as on OpenBSD).

**Interactions:**

- **Jails:** pledge inside a jail stacks with the jail's restrictions.
- **vkernel and NVMM:** the `vmm` promise (OpenBSD has `vmm` for vmd).
- **ptrace:** a pledged process can't be traced without `proc`; core dumps keep
  working.

**libc:** `pledge(2)`/`unveil(2)` wrappers, `<unistd.h>` prototypes, man pages
ported from OpenBSD.

### Regress

Port OpenBSD's `regress/sys/kern/pledge` and `regress/sys/kern/unveil` suites, plus
a DragonFly-specific sysctl/ioctl whitelist test.

---

## 6. Base daemons and FlyNAS (S9)

### Infrastructure

- **imsg:** port `imsg`/`imsg-buffer` (OpenBSD `lib/libutil`, ISC) into DragonFly's
  libutil. Every OpenBSD privsep daemon uses it, so it is a prerequisite for S12.
- **Privsep pattern:** a parent (privileged, minimal pledge), engine processes
  (unprivileged, chrooted to `/var/empty`, tight pledge), communicating over imsg
  socketpairs.

### Programs

| Program | Work |
|---|---|
| **sshd** | Update OpenSSH 9.8 → current; build with `SANDBOX_PLEDGE` (`sandbox-pledge.c` is already in `crypto/openssh`) once pledge exists. Free win |
| **LibreSSL** | Update 3.6.1 → current (many fixes since); pledge-friendly `libtls` |
| **dhcpcd** | Upstream dhcpcd supports privsep and pledge on OpenBSD; enable for DragonFly |
| **dhclient** | Replace with dhcpcd only (one DHCP client) or port OpenBSD's dhcpleased |
| **syslogd** | Port OpenBSD's privsep syslogd (TLS transport, pledge) |
| **dntpd** | Replace with OpenNTPD (privsep, pledge, HTTPS time constraints) or pledge dntpd |
| **pflogd, ftp-proxy, authpf** | Re-sync with OpenBSD versions (privsep + pledge) as part of S10 |
| **tcpdump** | OpenBSD's privsep tcpdump (the parser, the historically buggy part, runs pledged as `stdio`) |
| **ping, traceroute** | pledge after socket setup |
| **cron, inetd, rtadvd, rtsold, routed, route6d** | pledge/unveil; replace rtadvd/rtsold with OpenBSD's rad/slaacd in S12 |
| **devd, udevd, hotplugd, sensorsd, powerd, watchdogd** | pledge/unveil |
| **dhcpd / DNS / relayd** | New, ported in S12 |
| **ld.so, init, login, su, passwd** | unveil where meaningful; review setuid binaries in the audit |

### FlyNAS

| Component | pledge/unveil |
|---|---|
| **nginx master** | Root: `stdio rpath wpath cpath inet unix proc exec id sendfd recvfd` until workers are forked, then drop |
| **nginx workers** | `www`: `stdio rpath wpath cpath flock inet unix dns sendfd recvfd`, plus `prot_exec` (LuaJIT mcode toggling needs `mprotect` with `PROT_EXEC`). unveil `/usr/local/flynas` (r), data dirs (rwc), `/data/*` Drive chunk store (rwc), the DB (rwc), `/dev/urandom`. Thread-pool threads share the process pledge. Implement as an OpenResty module or an `init_worker_by_lua` FFI call |
| **flynas-helper** (setuid) | Pledge per verb (each verb knows exactly what it needs); unveil the few paths per verb. Highest-value target: it's the privilege boundary |
| **QEMU (app VMs)** | `stdio rpath wpath inet unix vmm` (NVMM) or `prot_exec` (TCG); unveil the VM image directory |
| **Seafile VM** | Unaffected (inside a guest) |

---

## 7. Security audit (A)

Continuous, not a one-off. Ordered by exposure for a NAS/firewall.

### Scope, in priority order

1. **Remotely reachable kernel code:**
   - **Packet path:** `if_ethersubr`, `ip_input`/`ip6_input`, ICMP/ICMPv6/ND, TCP,
     UDP, fragment reassembly, `bridge`, `vlan`, `lagg`, `gre`.
   - **Firewall and VPN code:** pf (all of it), WireGuard, CARP, pfsync.
   - **NIC drivers:** `genet`, `em`/`igb`/`ix`, USB NICs (`ure`, `axge`): RX descriptor
     handling, DMA length checks.
2. **Local privilege boundaries:**
   - **System calls:** argument handling (copyin/copyout lengths, integer overflow).
   - **Kernel interfaces:** ioctls (pf, bpf, tun/tap, wg, disk), sysctl handlers,
     devfs nodes and their permissions.
   - **Guest-facing code:** NVMM and the in-kernel virtio we added (guest → host),
     `flcrypt`/dm-crypt key handling.
3. **Setuid binaries and daemons:** every setuid program in base, `flynas-helper`, sshd
   integration (PAM/login), dhcpcd (parses network input as root), syslogd (network
   input), tcpdump parsers.
4. **FlyNAS web stack:**
   - **Application code:** Lua handlers (auth, TOTP, OIDC, Drive API), input
     validation, path traversal in Drive, SQL (parameterised everywhere?), CSRF,
     session handling, upload limits.
   - **Native code:** nginx config, the C called through the FFI (`blake3`,
     `fastcdc`): bounds checks.
5. **Our own kernel work since the fork:** the arm64 port, `uas`, `xhci`, `genet`,
   `bcmmbox`, hammer2 RAID6 and discard: new code that has never been reviewed by
   anyone else.

### Methods

- **Differential review against OpenBSD/FreeBSD fixes:**
  - **Errata:** list every pf, carp, pfsync and netinet fix in OpenBSD's errata and
    commit log since 2008, and every FreeBSD Security Advisory for the shared
    code; check each against our tree.
  - **Payoff:** cheapest high-yield step, do it first.
- **Fuzzing:**
  - **syzkaller:** port to DragonFly. Supported targets are FreeBSD, NetBSD,
    OpenBSD, Linux; adding DragonFly needs `kcov` (port FreeBSD's `kcov(4)`)
    and a syscall description file.
  - **Where to run it:** h2dev for x86, a QEMU arm64 VM for arm64.
  - **Packet fuzzing:** pf and the IP stack through `tap(4)` injection; libFuzzer
    harnesses for pf's ruleset parser (`pfctl`), the tcpdump parsers, and FlyNAS
    request parsing.
- **Sanitizers:**
  - **KASAN:** add it for the kernel (FreeBSD's KASAN is a good model).
  - **KMSAN:** later.
  - **Userland:** ASan/UBSan builds of daemons for testing.
- **Static analysis:** clang static analyzer and `-Weverything`-style warning sweeps on the
  kernel; CodeQL/semgrep queries for copyin length, missing `m_pullup`, unchecked
  integer arithmetic on lengths.
- **Manual review:** two-reviewer rule for scope items 1–2; AI-assisted review passes
  are allowed, but every finding is verified by a reproducer or a second read
  before it counts.
- **Process:**
  - **Tracking:** findings in `docs/security-audit.md` (severity, status, fix commit).
  - **Upstream:** report upstream (DragonFly security contact) for anything not
    specific to our fork, with coordinated disclosure.

---

## 8. pf, CARP and pfsync (S10, S11)

### S10. pf modernization (prerequisite)

pfsync's wire format and state export are tied to pf's state structures, so a
current pfsync needs a current pf.

**Port OpenBSD's pf** (current release) into DragonFly, keeping DragonFly's
concurrency design:

- **What we get:**
  - **Rule syntax:** `match` rules, `nat-to`/`rdr-to`/`binat-to`/`af-to` (NAT64),
    `divert-to`/`divert-packet`, `set prio`, `queue` (HFSC/FQ-CoDel replacing ALTQ).
  - **Tables and anchors:** current table and anchor code.
  - **Fixes:** fifteen years of bug and security fixes.
  - **Tooling:** `pfctl` with current syntax.
- **What we keep:**
  - **Per-CPU states:** per-CPU state trees (`tree_id[cpu]`) and the packet-to-CPU
    affinity from netisr hashing, so a state is only touched by one CPU.
  - **DragonFly structures:** mbuf, ifnet and pfil adaptation layers; LWKT tokens
    instead of OpenBSD's `NET_LOCK`/`PF_LOCK`.
- **Design point to settle first:**
  - **The problem:** OpenBSD's pf is written for one state table with a global
    lock (now with per-state mutexes and SMR reads).
  - **Options:** DragonFly's per-CPU state trees with packets pinned to CPUs is
    better for forwarding, but complicates NAT (both directions must hash to the
    same CPU, which the Toeplitz symmetric key handles) and pfsync (states come
    from all CPUs).
  - **Deliverable:** write a design note before porting: per-CPU trees with
    symmetric RSS (keep), or a global hash table with per-row locks (FreeBSD
    14's pf).
- **ALTQ:** replace with OpenBSD's `pf` queueing (HFSC + FQ-CoDel), or keep ALTQ
  temporarily.
- **Migration:** a `pfctl` translator or documented conversion of old syntax
  (`nat on ... ->` → `match out on ... nat-to`); FlyNAS's own rules (`#68` tap/bridge/pf
  work) updated.

**Exit:** OpenBSD's `regress/sys/net/pf_*` suites pass (ported); FlyNAS VM
networking works; forwarding benchmarks no worse than today.

### S11. CARP and pfsync

**CARP:** port OpenBSD's current `ip_carp.c`, replacing the 2007 FreeBSD version.

- **What we get:**
  - **Balancing:** `balancing ip`/`ip-stateless` (active-active load sharing).
  - **Unicast peers:** `carppeer` for unicast advertisements, needed on networks
    that drop multicast, and on cloud networks.
  - **Configuration:** multiple vhids per carp interface, `carpdemote` groups,
    IPv6 fixes.
  - **Authentication:** SHA1-HMAC advertisements (keep; it's what the protocol
    uses), with the counter-based replay protection.
- **Model choice:** OpenBSD keeps `carpN` pseudo-interfaces; FreeBSD 10+ moved
  to vhids on regular interface addresses. Use OpenBSD's model (pairs with pfsync
  and ifstated, matches the docs we'll port).
- **Kernel interaction:** link state, demotion counters on interface groups, `sysctl
  net.inet.carp.preempt`, `ifconfig` support.

**pfsync:** port OpenBSD's current pfsync (the 7.x rewrite, MP-safe, deferral
support).

- **States:** bulk updates on startup, deferred packets until the peer acknowledges
  the state (`defer`), IPv6.
- **Per-CPU export:** each CPU queues its own state updates; one pfsync output
  task batches them. This fits per-CPU state trees naturally.
- **Transport:** pfsync over a dedicated interface; optional over WireGuard
  between sites (instead of IPsec, which OpenBSD's docs recommend for this).
- **sasyncd** (IPsec SA sync) is not needed.

**ifstated:** port it for scripted failover (carp state → actions).

**Exit:** two-node failover test (two h2dev guests or two Pis + a client):
- **Failover:** kill the master; TCP sessions (ssh, a long download) through the
  firewall survive the failover; recovery and preemption work.
- **Active-active:** `ip-stateless` balancing works.

---

## 9. Routing daemons (S12)

### Comparison

| Function | DragonFly base | OpenBSD base | Port? |
|---|---|---|---|
| BGP | — (dports: FRR/BIRD) | **OpenBGPD** (`bgpd`, `bgpctl`), RPKI via `rpki-client` | **Yes**: OpenBGPD-portable exists; privsep (parent/SE/RDE/RTR), imsg, pledge; small and audited |
| OSPFv2/v3 | — | **ospfd**, **ospf6d** | Yes, for multi-router sites |
| RIP | `routed`, `route6d` | `ripd` | Replace with ripd (privsep) or drop RIP |
| EIGRP, LDP, DVMRP | — | `eigrpd`, `ldpd`, `dvmrpd` | No (niche; LDP needs MPLS) |
| Router advertisements | `rtadvd` | **rad** | Yes: rad is simpler, privsep, pledged |
| SLAAC client | `rtsold` | **slaacd** | Yes |
| DHCP server / relay | — | **dhcpd**, **dhcrelay**, dhcrelay6 | **Yes**, a firewall needs a DHCP server |
| DHCP client | `dhcpcd`, `dhclient` | `dhcpleased`, `dhcp6leased` | Keep dhcpcd (privsep upstream), drop dhclient |
| DNS resolver | — (`ldns` only) | **unbound**, **unwind** | Yes: unbound (DNSSEC validating resolver) for the LAN |
| Authoritative DNS | — | `nsd` | Optional |
| NTP | `dntpd` | **OpenNTPD** (HTTPS constraints) | Yes |
| Load balancer / relay | — | **relayd** | Yes: health checks + pf redirection, TLS relay |
| Failover scripting | — | **ifstated** | Yes (S11) |
| SNMP | — | `snmpd` | Optional |
| PPPoE / L2TP | `ppp` | `npppd`, `pppoe(4)` in kernel | In-kernel PPPoE for WAN links, later |

### Design details worth taking

- **Privilege separation via imsg:**
  - **Process split:** bgpd's parent (route socket, privileged), session engine
    (network, unprivileged), route decision engine (computation, no network,
    pledged `stdio`).
  - **Why it matters:** a bug in BGP message parsing lands in a chrooted process
    with no privileges and no route-socket access.
- **One config grammar per daemon** (`parse.y` style), `-n` config check, reload on
  `SIGHUP` without dropping sessions, and a control socket + `*ctl` tool.
- **Route priorities** (`RTP_STATIC`, `RTP_OSPF`, `RTP_BGP`, ...):
  - **Mechanism:** several daemons can install routes for the same prefix; the
    kernel picks by priority.
  - **DragonFly gap:** DragonFly has **no route priorities**, so bgpd/ospfd would
    fight. Kernel work: priority field in `rtentry` + multipath (ECMP) with
    priority, `RTM_*` messages carrying priority, `route(8)` support.
- **Routing domains / multiple tables** (`rdomain`, `rtable`):
  - **Uses:** separate management and data planes, VRF-lite, per-tenant tables;
    pf's `rtable` action selects a table per rule.
  - **DragonFly gap:** none today. Kernel work: table id in routing lookups and
    sockets.
- **Route labels and interface groups:** pf rules and daemons refer to groups (`egress`)
  and route labels. DragonFly already has interface groups (`if_addgroup` in
  `sys/net/if.c`); add the automatic `egress` group (interfaces holding the
  default route) and route labels.
- **Lookup structure:**
  - **OpenBSD:** replaced radix with **ART** (Allotment Routing Table) for MP-safe,
    lock-free lookups.
  - **DragonFly:** **replicates the radix tree per CPU** (`rt_tables[MAXCPU]`):
    lock-free lookups by design, but N copies of memory, and updates broadcast to all
    CPUs.
  - **Full BGP table:** about 1M IPv4 routes + 200k IPv6. Per-CPU radix replicas
    cost too much memory on a 4-core box. See §10 for the replacement (DXR/poptrie
    with one shared read-mostly structure).
- **RPKI:** `rpki-client` (route origin validation) is a must for any BGP-speaking
  firewall.

**Order:** imsg (S9) → route priorities → unbound, dhcpd, rad/slaacd, OpenNTPD
(useful for every firewall) → relayd, ifstated → OpenBGPD + rpki-client, ospfd
→ rdomains.

---

## 10. Parallel forwarding (S13)

### What DragonFly has

- **Per-CPU network threads (netisr):** packets are hashed (Toeplitz, hardware RSS
  where the NIC has it, software otherwise) to a CPU and processed there end to end.
- **Per-CPU structures:** per-CPU pf state trees; per-CPU routing table replicas;
  per-CPU TCP/UDP PCB tables.
- **NIC side:** multi-queue NIC support (`ifq` subqueues, `if_ringmap`), polling
  (`if_poll`).
- **Fast paths:** netmap (`sys/net/netmap`); `ip_flow.c` fast-forward cache (FreeBSD
  2001 code).

That is a sound base (DragonFly was early with this design). Gaps:

- **Locks on the forwarding path:** pf ruleset evaluation and `pf_consistency_lock`.
- **No batching:** packets go through the stack one at a time.
- **No modern FIB lookup:** radix per CPU (memory, cache misses).
- **No established-flow fast path:** every packet walks the full input → pf →
  route → pf → output path.
- **Single-queue NICs:** on the Pi, `genet` has one RX queue in our driver; software RSS
  works but costs a hash per packet on the receiving CPU.

### What FreeBSD does

- **epoch(9) / `net_epoch_preempt`:** lockless readers for ifnet, routes, pf rules,
  freed after a grace period. DragonFly's per-CPU replication solves the same problem
  differently; an epoch-style mechanism would let us share one read-mostly copy
  (routes, pf rules, tables) instead of replicating or locking.
- **`ip_tryforward()`:** the fast forwarding path, enabled by default since FreeBSD 10.
  Plain forwarding skips most of `ip_input`/`ip_output` when no options or local
  delivery apply, with pfil hooks still called. Replace our 2001 `ip_flow` cache
  with this design.
- **Modular FIB lookup (`fib_algo`, FreeBSD 13):**
  - **Algorithms:** pluggable lookup algorithms per table size, including **DXR**
    (very fast, compact, built from the radix) and a radix fallback; rebuilt in the
    background on change.
  - **Fit:** DXR is a good fit for DragonFly: one compact structure, read-only on
    the hot path.
- **pf on FreeBSD 14:** per-row locked hash tables for states, per-CPU counters,
  `pf` SMP improvements; compare with our per-CPU trees in the S10 design note.
- **iflib + RSS:** consistent multi-queue driver framework, RSS kernel option tying
  queues, netisr and PCB groups to the same CPUs.

### What Linux does

- **NAPI** (interrupt → poll with a budget): DragonFly's `if_poll` is similar; make sure
  drivers we care about (`genet`, `em`/`igb`) use interrupt moderation + polling well.
- **Batching:** `netif_receive_skb_list`, GRO batching. Processing a vector of
  packets per stage keeps code and data in cache; **the biggest single win for
  small packets**. Plan: netisr dequeues up to N mbufs and runs each stage over
  the batch (input checks → pf → route lookup → output enqueue), with
  prefetching.
- **GRO for forwarding:**
  - **Mechanism:** Linux merges TCP segments on receive, forwards the big packet,
    and resegments at egress (GSO, or hardware TSO).
  - **DragonFly:** has LRO in some drivers but not for forwarding. Software GRO +
    GSO would cut per-packet cost for bulk TCP through the firewall. This ties in
    with the UDP GSO/GRO work proposed in `storage-design.md` §6.
- **RPS/RFS/XPS:**
  - **What they are:** software RSS (DragonFly has it), flow steering to the CPU
    where the application runs (relevant for the NAS, not forwarding), transmit
    queue selection by CPU.
- **nftables flowtable** (software flow offload):
  - **Mechanism:** once conntrack has an established flow, later packets match a
    flow-table entry at ingress and go straight to the output device with NAT
    applied, skipping routing and the full ruleset.
  - **Speed-up:** several times for established flows.
  - **Plan:** a pf "flow" fast path: per-CPU flow cache keyed by the 5-tuple,
    filled when pf creates a state with `keep state` + no per-packet actions
    (no `log`, no `divert`), invalidated on ruleset/route/state change. This is
    the modern version of what `ip_flow.c` tried to do.
- **XDP / page_pool:** early drop and redirect at the driver before mbuf allocation.
  DragonFly's netmap covers the user-space side; an in-kernel early-drop hook
  (blocklist tables checked in the driver RX path) helps against floods. Lower
  priority.
- **FIB trie (LC-trie) with RCU:** one shared structure, lock-free reads. Same
  conclusion as FreeBSD's DXR: replace per-CPU radix replicas with one compact,
  read-mostly lookup structure published with an epoch/RCU-style grace period.

### Plan

1. **Measure first:**
   - **Packet generator:** `pkt-gen` (netmap) on a second box or VM; on x86 h2dev
     with virtio multiqueue, and on the Pi with genet + a USB3 GbE NIC (the realistic
     two-port Pi firewall).
   - **Metrics:** Mpps per core for 64-byte packets, Gbit/s for IMIX and
     1500-byte packets, latency under load, with pf off, pf with a small ruleset,
     pf with NAT + 10k states.
   - **Profiling:** `kcollect`/`pmcstat`-style profiling (check what works on arm64)
     to find where cycles go before changing anything.
2. **Replace `ip_flow` with an `ip_tryforward`-style fast path** (small, well-understood).
3. **pf rule evaluation without the consistency lock on the read path**:
   - **Reads:** rulesets published by pointer swap with a grace period (epoch-style),
     so readers never block.
   - **Per-CPU counters:** for rule statistics.
4. **Batching through netisr** (dequeue N, process per stage).
5. **pf established-flow fast path** (flowtable-style cache).
6. **FIB:** DXR-style compact lookup with one shared copy, epoch-published; keep
   radix as the control-plane structure. Needed before full BGP tables (S12).
7. **GRO/GSO for forwarded TCP.**
8. **Pi-specific:**
   - **genet:** multiple RX/TX rings where the hardware allows (GENET has
     priority rings, not RSS hashing; use software RSS to spread to CPUs).
   - **Interrupts:** interrupt moderation tuned for forwarding (already tuned for
     latency in the hypervisor work, 2026-11-26).
   - **USB NIC:** check the second NIC's xhci path cost.

---

## 11. Risks

| Risk | Mitigation |
|---|---|
| Mitigations break LuaJIT (mcode placement, `prot_exec`), QEMU TCG (RWX), or vkernel (raw syscalls) | Test each phase with the FlyNAS suite, VM tests and NVMM; documented `wxneeded` / exemption list |
| Performance cost on the 4-core Pi (malloc, retguard, pinsyscalls) | Benchmarks per phase, cooling first; OpenBSD runs these on similar hardware, but measure |
| Boot relinking bricks the Pi (no automatic fallback) | Verify before install, keep `kernel8-good.img`, use firmware `tryboot` |
| pf port is huge and touches the firewall rules FlyNAS uses | Design note first, ported regress suites, syntax migration notes, keep the old pf on a branch until the new one passes |
| Toolchain patches (RETGUARD, pinsyscalls) to maintain against LLVM releases | Pin LLVM version, small patch set, rebase once a year |
| Diverging from DragonFly upstream | Upstream generic pieces (pledge/unveil, malloc, W^X, PIE, CARP/pfsync) as separate commits |
| Host overheating during LLVM/world builds | Build lock, `-j2`, overnight builds |
| Audit findings in our own new code (arm64 drivers, RAID6) | Audit scope item 5, two-reviewer rule |

---

## 12. Immediate next steps

1. Pi cooling, then S0 benchmarks and `tools/secregress` skeleton.
2. Differential review of pf/carp/pfsync/netinet fixes since 2008 (cheap, high
   yield; feeds S10).
3. S1 quick wins: `vm.randomize_mmap=1` default, SSP-strong, FORTIFY, RELRO/BIND_NOW,
   PIE in `share/mk`; ELF load-base randomization.
4. Write the S10 pf design note (per-CPU trees vs global hash).
5. Start the LLVM patch build (RETGUARD + pinsyscalls) in the background, overnight.
