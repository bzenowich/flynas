# QEMU on DragonFly arm64 (Raspberry Pi 4), TCG only

Goal: run FlyNAS app VMs (Forgejo, Vaultwarden, later Seafile) on the Pi.
Today they need NVMM, which is x86-only, so the Pi has no app VMs at all.
This plan ports QEMU to DragonFly arm64 using pure emulation (TCG). It is
the first step of `dfly-arm.md` §4c:

- The app recipes keep their model: an Alpine VM with cloud-init, running
  Docker images. On arm64 they use Alpine aarch64 and the arm64 images.
- When the NVMM arm64 backend exists, the same VMs only change
  `-accel tcg` to `-accel nvmm`.

Status: plan, 2026-11-23. Progress notes go at the end (§9).

## 1. Starting point

- **Kernel and hardware:**
  - Kernel #68: all 8 GB (Progress 9a), tap, bridge and pf built in,
    SCTLR UCT/UCI set (so a JIT can flush the icache from user mode).
  - The Pi runs at 1200 MHz (2.4 A supply); 4× Cortex-A72 (ARMv8.0: no
    LSE atomics, no pointer auth, no SVE).
- **Userland:**
  - No compiler, no `pkg` on the Pi. Everything is cross-built on the host
    with `tools/host/ubin/cc` (clang-18) against `tools/sysroot`, the same
    way as `bin/arm-flynas-runtime` (Progress 8a).
  - The sysroot has what QEMU's portable code needs: `libz`, `iconv`,
    `getcontext`/`makecontext`/`swapcontext` (aarch64 libc, `lib/libc/
    aarch64/gen/makecontext.c`), `ppoll`, `pipe2`, `sigaltstack`,
    `clock_nanosleep`, `posix_memalign`. It has no `eventfd`, `memfd` or
    `copy_file_range`, and QEMU has fallbacks for all three.
  - The host has meson 1.9.1, ninja 1.11.1, python3 with venv and
    pkg-config. QEMU's configure builds its own venv with the bundled
    meson.
- **x86 reference:** h2dev runs DPorts `qemu-9.2.0_1` with glib 2.80.5,
  pixman 0.44.2, libslirp 4.9.1, dtc 1.7.1, libffi 3.4.6, pcre2 10.43.
- **DragonFly patches** (DeltaPorts `ports/emulators/qemu/dragonfly/`):
  - `meson.build`: add `dragonfly` to the supported OSes; NVMM; inotify.
  - `util/meson.build`: treat dragonfly like freebsd for `oslib-posix`.
  - `block.c`: no `<sys/disk.h>`.
  - `util/coroutine-ucontext.c`: `sigsetjmp(env, 1)`, because DragonFly's
    `makecontext` leaves signals blocked.
  - ppc `round_page` `#undef`s, irrelevant here.
  - Configure flags: `--disable-netmap --disable-libdw` (DragonFly's
    `<elf.h>` lacks `Elf64_Lib`).
  - glib20 carries small DragonFly patches (gio mounts, `gmodule`
    `RTLD_DEFAULT`, `g_unix_fd_query_path` via `/proc/self/fd`).
  - pixman and libslirp have none.

## 2. Version choice

QEMU **9.2.x** (latest point release, pinned by sha256), the same as
h2dev. One QEMU version on both architectures keeps `flynas-helper`'s
argument vectors and QMP behaviour identical. The DPorts patches above
apply to 9.2. Moving both architectures to a newer QEMU is a separate
later step.

Dependencies use h2dev's versions: glib 2.80.5, pixman 0.44.2,
libslirp 4.9.1, libffi 3.4.6, and pcre2 10.43 (already built for the
runtime). dtc comes from QEMU's bundled subproject (`--enable-fdt=internal`).
gettext is left out (glib with `-Dnls=disabled`), and so are zstd and lzo.

## 3. Build: `bin/arm-qemu`

A new script modelled on `bin/arm-flynas-runtime`: pinned tarballs with
sha256 into `tools/ports/qemu-pi/src`, built into a staging prefix
`tools/ports/qemu-pi/stage/usr/local`, packed into
`qemu-aarch64-dragonfly.tgz`.

1. **meson cross file** (`tools/ports/qemu-pi/cross.ini`):
   - `c = tools/host/ubin/cc`, `ar`/`strip` = llvm-*-18;
   - `system = 'dragonfly'`, `cpu_family = 'aarch64'`;
   - sysroot flags as the runtime script uses;
   - `pkg-config` with `PKG_CONFIG_LIBDIR=stage/usr/local/lib/pkgconfig`
     and `PKG_CONFIG_SYSROOT_DIR` unset (the stage paths are host paths
     at build time; the libraries install to `/usr/local/lib` on the Pi,
     with rpath `/usr/local/lib`).
2. **Build order:** libffi (autotools, `--host=aarch64-unknown-dragonfly`),
   glib (meson; `-Dtests=false -Dintrospection=disabled -Dnls=disabled
   -Dlibmount=disabled -Dselinux=disabled -Dxattr=false`, DeltaPorts
   patches), pixman (meson; `-Da64-neon=enabled` if it builds, else
   disabled), libslirp (meson).
3. **QEMU configure:**
   ```
   --cross-prefix=… --cc=tools/host/ubin/cc --host-cc=cc
   --prefix=/usr/local
   --target-list=aarch64-softmmu,x86_64-softmmu
   --enable-tcg --enable-slirp --enable-fdt=internal --enable-tools
   --disable-docs --disable-gtk --disable-sdl --disable-opengl
   --disable-curses --disable-spice --disable-netmap --disable-libdw
   --disable-werror --disable-capstone --disable-vnc-jpeg --disable-png
   ```
   - Keep VNC enabled (plain), so a guest can be looked at in an
     emergency. FlyNAS itself uses only the serial console and QMP.
   - Apply the DeltaPorts patches, plus any new arm64 DragonFly patches
     as numbered files in `tools/ports/qemu-pi/patches/` (keep them
     upstreamable).
   - `x86_64-softmmu` is cheap to add. It lets the existing x86 catalog
     run unmodified, much more slowly (x86-on-arm TCG); it serves as a
     comparison and a fallback.
4. **Install set:**
   - `qemu-system-aarch64`, `qemu-system-x86_64`, `qemu-img`;
   - `share/qemu`: `edk2-aarch64-code.fd` and `edk2-arm-vars.fd` (QEMU
     ships them compressed in `pc-bios/`), `efi-virtio.rom`, keymaps;
   - the dependency `.so`s;
   - strip all binaries.
   - The runtime tarball (`flynas-runtime-aarch64.tgz`) is unchanged;
     QEMU ships separately and `install.sh` takes it with
     `FLYNAS_QEMU=<tgz>`.

Host load: glib and QEMU are big C builds. Build with `-j2` under `nice`,
one heavy build at a time (§7). QEMU with two targets is roughly 2500 files.

## 4. Expected porting problems

Each one gets a test in §5 before anyone works around it.

| Area | Risk | Plan |
|---|---|---|
| Coroutines | `coroutine-ucontext` on aarch64 libc: `makecontext` argument passing, signal mask (DeltaPorts patch), stack alignment | `tests/unit/test-coroutine` on the Pi; fall back to `--with-coroutine=sigaltstack` if ucontext is broken |
| TCG code buffer | Needs `mmap(PROT_READ\|WRITE\|EXEC)`, or split-wx (`--enable-tcg` with `-accel tcg,split-wx=on`). DragonFly arm64 may refuse RWX user mappings. | small C test first; split-wx if RWX fails (it maps the buffer twice through a memfd/shm — check `tcg/region.c`'s fallback on BSD: `shm_open` or `MAP_SHARED` anon) |
| icache flush | `__builtin___clear_cache` → `DC CVAU`/`IC IVAU`, `CTR_EL0` | fixed in the kernel (#65); QEMU's `util/cacheflush.c` aarch64 path reads `CTR_EL0` itself |
| Host CPU features | `util/cpuinfo-aarch64.c` probes LSE/LSE2/BTI etc. via `getauxval`/`elf_aux_info`/sysctl per OS | add a DragonFly branch (no features → v8.0 baseline; it must not fault) |
| vCPU kick | `SIG_IPI` (SIGUSR1) between QEMU threads, `pthread_kill` | covered by booting `-smp 4` |
| Timers | `CLOCK_MONOTONIC`, `ppoll`, `timer_create` not needed | covered by `test-aio`, `test-timed-average` |
| tap | `net/tap-bsd.c` has DragonFly cases (DPorts x86 uses it) | test with `-netdev tap` on the Pi |
| Block | `block/file-posix.c`: DragonFly `DIOCGPART` for raw devices; files fine | images are files on HAMMER2/UFS; don't pass raw disks |
| Guest RAM | anonymous `mmap` of 1–2 GB, `madvise` | fine with 8 GB now |
| 128-bit atomics | TCG for an aarch64 guest wants host 128-bit atomics for LSE2 guests; the A72 has none | QEMU falls back to the exclusive-lock path (`cpu_loop_exit_atomic`); slower but correct; `-cpu cortex-a72` guests don't need it |
| `util/oslib-posix.c` | `qemu_get_exec_dir` via `KERN_PROC_PATHNAME` sysctl, `qemu_alloc_stack` guard pages, `os_mem_prealloc` | treat dragonfly like freebsd (DeltaPorts patch) |

## 5. Test plan

Run each stage on the Pi with the locks in §7. A stage passes when its exit
criterion holds; record the numbers in §9.

**T0, the build.**
- `bin/arm-qemu` from clean produces the tarball.
- `llvm-readelf -h` shows AArch64, and `-d` shows only sysroot or
  `/usr/local/lib` NEEDED entries.
- Re-running it is a no-op.

**T1, the tools.** Install to the Pi (`tar -xzpf … -C /`, `ldconfig -m
/usr/local/lib`). Then:
- `qemu-system-aarch64 --version` and `-machine help` work;
- `qemu-img create/convert/check/info` work on qcow2 and raw;
- `qemu-img convert` of a 2 GB image round-trips with matching sha256.

**T2, QEMU's own unit tests.**
- Cross-build `tests/unit` (`ninja tests/unit/test-*`) and copy them to
  the Pi.
- Must pass: `test-coroutine`, `test-aio`, `test-aio-multithread`,
  `test-thread-pool`, `test-bitops`, `test-qemu-opts`, `test-util-sockets`,
  `test-qht`, `test-rcu-list`, `test-int128`, `test-bufferiszero`,
  `test-qgraph`.
- Any failure is a porting bug; fix it before T3.

**T3, the first guest boot.**
- Boot Alpine aarch64 `linux-virt` with `-kernel`/`-initrd` (netboot
  files), using `-M virt -cpu cortex-a72 -accel tcg,thread=multi -m 1024
  -nographic -serial mon:stdio`, to the initramfs shell.
- Then the Alpine aarch64 UEFI cloud image (`nocloud_alpine-*-aarch64-
  uefi-cloudinit`), booted with the edk2 pflash firmware and a NoCloud
  seed ISO, to a login with the seed's ssh key.
- **Exit:** 20 consecutive boots of the cloud image at `-smp 1`, `2` and
  `4`, no hang, boot time recorded (expect minutes, not seconds).

**T4, CPU speed.**
- Inside the guest: `openssl speed -seconds 3 sha256 aes-128-cbc`,
  plus a compile (`apk add build-base; time make` of a small C program),
  plus `7z b` if available.
- Compare `openssl speed` with the DragonFly host running natively
  (`/usr/bin/openssl`).
- **Exit:** a slowdown factor table. If it's above 20× for `openssl`,
  investigate the TCG flags (`tb-size`, `-cpu` model) before going on.

**T5, disk.**
- virtio-blk on a raw image and on a qcow2 image, both on a HAMMER2
  filesystem (see §7 for where).
- Inside the guest: `dd` 1 GB write and read, and `fio` randread 4k if
  available.
- Integrity: write 1 GB of random data in the guest, power the guest off,
  check sha256 from the host (raw) or after a re-boot (qcow2).
- **Exit:** the data matches, and throughput is recorded.

**T6, network.**
- tap0 on the FlyNAS `flynas0` bridge, pf NAT, dnsmasq DHCP (dnsmasq must
  be cross-built: add it to `bin/arm-flynas-runtime`).
- Guest gets an address, `apk update` works through NAT, and the host can
  reach a guest port.
- `iperf3` or `nc | dd` guest↔host: record throughput.
- Also test `-netdev user` (slirp) as the fallback.

**T7, containers.**
- Docker in the guest (`apk add docker`, the forgejo recipe's steps).
- Run `codeberg.org/forgejo/forgejo:<ver>` (multi-arch) and
  `vaultwarden/server` (multi-arch).
- Time to first HTTP 200 from the host; page-load time; RSS.

**T8, FlyNAS integration.**
- **`flynas-helper vmstart`:**
  - pick the QEMU binary and machine arguments by `uname -p`;
  - on aarch64: `-M virt -cpu cortex-a72 -accel tcg,thread=multi,
    tb-size=256`, and pflash `edk2-aarch64-code.fd` plus a per-VM vars
    copy;
  - no `kldload nvmm`;
  - `-cdrom` becomes a virtio-scsi CD, since `virt` has no IDE.
- **Lua and UI:**
  - `HAVE_VMS` becomes "has QEMU" instead of "is x86_64";
  - the UI shows "emulated (slow)" on arm64.
- **`install.sh`:**
  - `FLYNAS_QEMU=<tgz>`;
  - the Alpine aarch64 base image;
  - pf and dnsmasq setup as on x86.
- **Recipes:** keep the same YAML; pick the image tag per architecture
  where the upstream image isn't multi-arch.
- **Exit:**
  - On the Pi, the UI creates a VM, starts it, shows its console and stops
    it.
  - The Forgejo app installs from the catalog and logs in through FlyNAS
    SSO (adapt `tools/uitest/run-app-sso.sh`).
  - On h2dev: `bin/deploy` plus `tools/uitest/run-all.sh` still pass, so
    x86 has no regression.

**T9, soak.**
- One Forgejo VM runs for 12 h under a light scripted load (git push/clone
  every minute).
- Watch the Pi's temperature (`hw.sensors`/bcmtemp), the guest's RSS and
  QEMU's RSS.
- **Exit:** no hang, no leak above 10%, and the temperature stays below
  80 °C.

## 6. Work split (subagents)

The coordinator (the main session) owns the plan, kernel builds and
deploys, reboots, and the serial console. Subagents never deploy a kernel
or reboot the Pi. If one finds a kernel bug, it writes the patch and a
reproducer into `tools/ports/qemu-pi/kernel/` and reports back.

| Agent | Scope | Hardware |
|---|---|---|
| **A, qemu-build** | `bin/arm-qemu`; deps + QEMU cross-build; T0. Then porting fixes in QEMU/glib for T1–T5 failures, iterating with B's reports | host build lock |
| **B, qemu-pi** | T1–T7 on the Pi: install, unit tests, guest boots, benchmarks; writes results and failures to `tools/ports/qemu-pi/results/` | Pi lock (+ host build lock when it rebuilds) |
| **C, flynas-vm-arm** | T8 code: helper/Lua/install.sh/recipes for arm64; dnsmasq in `bin/arm-flynas-runtime`; x86 regression on h2dev | h2dev lock; host build lock for cross-builds; Pi lock for the Pi-side T8 run |

- A and B are sequential at first: B needs A's T0. After that they
  alternate. B finds a failure, and A (or B itself, holding the build
  lock) fixes it.
- C's x86 work is independent and can run alongside A from the start.
  C's Pi-side T8 waits for T6.

## 7. Shared hardware rules

The coordinator puts these in every agent prompt.

- **Locks** (`tools/locks/`, created by the coordinator):
  - `host-build.lock`: every heavy host job, meaning any `make`, `ninja`
    or `meson compile`, takes it with `flock tools/locks/host-build.lock
    nice …`. One heavy job at a time, `-j2` at most. The host overheats.
  - `pi.lock`: every Pi session that changes state or runs a guest takes
    it (`flock -w 600 tools/locks/pi.lock …`). Read-only probes (uptime,
    sysctl) don't need it.
  - `h2dev.lock`: the same rule for h2dev (`bin/deploy`, uitests).
- **The Pi's disks:**
  - da0–da3 `s1` are the RAID6 suite's slices. Agents never write to any
    `da*` device.
  - Guest images live in `/vm`: 64 GB UFS on da3 GPT index 5
    (`da3s5`). It's `noauto` in fstab and mounted from `rc.local`, so a
    missing disk can't stop the boot. It's UFS, not HAMMER2, because
    `tools/pi-h2deploy.sh` refuses to run while any hammer2 filesystem is
    mounted. The SD root has about 1 GB free; nothing big goes there.
- **Guests:**
  - At most one running guest per agent. Kill every guest you started
    before releasing the Pi lock (`pkill -f qemu-system` only matches
    QEMU, not your shell).
  - Total guest RAM at most 4 GB.
- **Heat:** stop and report if `hw.sensors.cpu0.temp0` (bcmtemp) goes
  over 80 °C.
- **No polling loops left behind:** every `while`/`until`/`sleep` loop
  must end with the command that started it.
- **If the Pi stops answering ssh**, stop and report. Don't reboot it
  remotely. The coordinator has the serial console (`dfly/console.log`,
  `dfly/serial-in.sock`).
- **The Pi's FlyNAS service stays running**, and agents don't touch its
  DB except through the API in T8.

## 8. Order and rough effort

1. Coordinator: kernel #68 (tap/bridge/pf), `/vm` filesystem, locks.
   Done before agents start.
2. A: deps + QEMU build, T0. About a day of agent time, mostly build
   time.
3. B: T1–T3. Expect at least one coroutine or TCG-buffer porting bug.
4. B: T4–T7. C in parallel from step 2.
5. C: T8 on the Pi.
6. Coordinator: T9 soak, docs, commits.

## 9. Progress

- 2026-11-23, coordinator:
  - Kernel #68 (built as `#0` after a reconfig) adds tap, bridge, pf and
    pflog to `ARM64_RPI4`; `tap` + `bridge addm` and `pfctl -si` work.
  - `/vm` created; locks in `tools/locks/`.
  - Agents A (build) and C (integration) started.
  - Gotcha: after a config change, `bin/arm-kbuild` must run `depend`
    before `all` (`-n … depend`, then the deploy). An `all`-only run races
    the forwarding headers and `assym.s`.
- 2026-11-23, agent A: **T0 passes.**
  - `bin/arm-qemu` builds QEMU **9.2.4** (the latest 9.2 point release) with
    libffi 3.4.6, pcre2 10.43 (same flags as the runtime, so both tarballs'
    `libpcre2-8.so.0` are interchangeable), glib 2.80.5, pixman 0.44.2
    (`a64-neon` on) and libslirp 4.9.1. It packs
    `tools/ports/qemu-pi/qemu-aarch64-dragonfly.tgz`: 17.7 MB, of which the
    two 64 MB edk2 aarch64 images are 134 MB unpacked (mind the SD root).
  - Clean build ≈ 15 min at `-j2` (QEMU 12 min); a no-change rerun takes
    1 s. Each step is stamped with a key over its recipe, sources, patches
    and the previous step's key.
  - All binaries are AArch64 with RUNPATH `/usr/local/lib:/usr/lib/gcc80`
    (clang's DragonFly driver adds the second). NEEDED entries outside
    `/usr/local/lib` are only base libs: `libc.so.8`, `libm.so.4`,
    `libz.so.3`, `libutil.so.4`, `libpam.so.3`.
  - The T2 unit tests are in `tools/ports/qemu-pi/unit-tests/`. They need the
    tarball's libraries installed.
  - Changes from §3:
    - `xpkg-config` sets `PKG_CONFIG_SYSROOT_DIR` to the stage, so the `.pc`
      files' `/usr/local` paths resolve into it. zlib gets a hand-written
      `.pc` (`-lz` from the sysroot).
    - Meson builds use `-Db_lundef=false`: DragonFly's `environ` is in
      `crt1.o`, so `libglib` can't link with `--no-undefined`.
    - glib's libintl is the pinned `proxy-libintl` subproject, linked in
      statically, because the sysroot has no libintl.
    - The 9.2.4 tarball has no `subprojects/dtc`, so dtc 1.7.2 is fetched
      and linked in statically (patch 0010).
    - Extra `--disable-*` flags so nothing is picked up by accident: gio,
      gnutls/nettle/gcrypt, zstd/lzo/snappy/bzip2, libssh, curl, libusb,
      usb-redir, smartcard, iscsi/nfs, nvmm/kvm/xen and the guest agent.
      Also `--disable-stack-protector` (as DPorts does) and
      `--audio-drv-list=`. PAM is detected, hence `libpam.so.3`.
    - `cpuinfo-aarch64.c` needs no code. DragonFly has no `elf_aux_info`, so
      nothing is probed and TCG uses the ARMv8.0 baseline; patch 0005 only
      documents this. `cutils.c` now finds the executable's directory
      through `KERN_PROC_PATHNAME`, and the firmware lookup is relative to
      it (0006).
  - To test first on the Pi:
    - **RWX code buffer.** split-wx needs memfd, which DragonFly lacks, so
      TCG maps its buffer `PROT_READ|WRITE|EXEC`. If the kernel refuses,
      every start fails in `tcg_region_init`. The fix would be a
      `shm_open(SHM_ANON)` fallback in `util/memfd.c`.
    - `test-coroutine`, which exercises the DPorts signal-mask workaround.
    - Firmware lookup (`-L help`; edk2 pflash by bare name).
