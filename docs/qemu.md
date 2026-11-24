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
- 2026-11-24, agent B (Pi tests). **T1–T5 and T7 pass; T6 is partial**
  (no flynas0/pf NAT/dnsmasq on the Pi). The scripts are in
  `tools/ports/qemu-pi/pi/` and the logs in `tools/ports/qemu-pi/results/`.
  No QEMU patch was needed. One kernel bug was found: precise `ppoll`
  timeouts are rounded to the hardclock tick. Write-up and a two-line fix are in
  `tools/ports/qemu-pi/kernel/NOTES.md`.
  - **Install.**
    - `tar -xzpf qemu-aarch64-dragonfly.tgz -C /` then
      `ldconfig -m /usr/local/lib`. This leaves `/` with 874 MB free
      (1980 MB slice).
    - Work tree on the Pi: `/vm/qemu-pi/{pkg,img,seed,bin,runs,data,netboot,unit-tests}`.
    - `/vm` is UFS on `da3s5`, not HAMMER2.
    - Guest helper `vm.sh`:
      - `start [-s SMP] [-m MB] [-k] [-n NAME] [-x ARGS]`, plus `ssh` and `stop`;
      - enforces one guest, ≤ 2 GB RAM and ≤ 4 vCPUs, and runs QEMU under `timeout`;
      - the command line is in the script.
  - **T1 pass.**
    - `--version`, `-machine help` and `-cpu help` (lists cortex-a72 and max)
      all work.
    - `-L help` lists `/usr/local/bin/../share/qemu-firmware` and `…/share/qemu`,
      so patch 0006 works.
    - **RWX code buffer works**: edk2 reaches its UEFI shell in < 40 s.
    - `-vga none -display none` works on `virt`.
    - `edk2-aarch64-code.fd` and `edk2-arm-vars.fd` are both 67108864 bytes.
    - `qemu-img` create, info and check all work on qcow2 and raw.
    - 2 GB round trip raw→qcow2 (8.9 s) and back to raw (7.8 s): the sha256
      matches and `qemu-img compare` is identical.
  - **T2 pass.** All 12 tests are ok:
    - coroutine 12, aio 27, aio-multithread 5, thread-pool 6, bitops 6,
      qemu-opts 19, util-sockets 8, qht 2, int128 11, bufferiszero 1,
      qgraph 23;
    - rcu-list 3 under `-m quick`; the full run is too long.
    - Coroutine perf:
      - lifecycle 1M in 0.26 s; yield 24 s; cost 30 s;
      - `/perf/nesting` is still running at 120 s. 1000-deep nesting
        overflows the coroutine pool, so each pass mmaps ~600 stacks. That is
        slow, not wrong.
  - **T3, first boots.**
    - Netboot `vmlinuz-virt` + initramfs, smp 2 / 1 GB: initramfs shell in
      34 s; guest init starts at 10.6 s.
    - Cloud image `alpine-3.24.4-aarch64-cloudinit-r0.qcow2`
      (sha512 checked) with edk2 pflash and a NoCloud seed.
      Time from launch to ssh:
      - first boot with cloud-init: smp 4 / 2 GB 390 s, smp 4 / 1 GB 371 s;
      - smp 2 / 1 GB: cloud-init finished at 426 s.
    - Alpine reruns every cloud-init stage on *every* boot, about 4 min under
      TCG, and sshd only starts after cloud-final. A kept-disk reboot took 489 s.
    - With `/etc/cloud/cloud-init.disabled` touched after the first boot, a
      reboot takes **~200 s** (smp 4).
    - Poweroff takes ~58 s.
    - **Exit loop** (`pi/bootloop.sh SMP 20`):
      - boot 1 fresh, boots 2–20 on the kept disk with cloud-init disabled;
      - each boot checks guest `nproc` and greps `dmesg` and the serial log
        for oops, segfault and illegal-instruction markers.
      - smp 4 / 1 GB: **20/20 OK**:
        - first boot 371 s, then 196–205 s (median 200 s);
        - 0 crash markers;
        - Pi 59–62 °C.
      - smp 2 / 1 GB: **20/20 OK**:
        - first boot 350 s, then 190–207 s (median 195 s);
        - 0 crash markers.
      - smp 1 / 1 GB: **20/20 OK**:
        - first boot 322 s, then 204–209 s (median 207 s);
        - 0 crash markers.
      - Boot time hardly depends on `-smp`. Boot is mostly serial, and
        the timer quantisation below adds idle waits.
      - No hangs in the 60 boots. Pi temperature stayed at 58–62 °C.
  - **T4 pass** (well under 20×).
    - Setup:
      - guest smp 4 / 2 GB, `-cpu cortex-a72`, OpenSSL 3.5;
      - native is the Pi with LibreSSL 3.6.1 at 1200 MHz.
      - Native has no AES/SHA instructions (TCG emulates them for the guest).
    - `openssl speed`, 8 KB blocks:

      | | native | guest | slower by |
      |---|---|---|---|
      | sha256 | 82.8 MB/s | 27.2 MB/s | 3.0× |
      | aes-128-cbc | 72.0 MB/s | 14.3 MB/s | 5.0× |

    - On the 10 MB vmlinuz, native vs guest (slower by):

      | | native | guest | slower by |
      |---|---|---|---|
      | `xz -6 -T1` | 9.9 s | 105 s | 10.7× |
      | `gzip -6` | 1.2 s | 16.6 s | 13.9× |
      | `bzip2 -9` | 5.8 s | 100 s | 17.4× |
      | `xz -d` | 0.32 s | 3.0 s | 9.5× |

    - `7z b 1 -md22` total rating: `-mmt1` 139 MIPS, `-mmt4` 427 MIPS.
      That is 3.07× scaling, so MTTCG works.
    - gcc on an 803-line generated C file: `-O2` 7 min 36 s, `-O0` 68 s.
    - fork+exec of `/bin/true`: 55 ms.
    - An idle guest costs ~6% of one host core.
    - `apk add openssl build-base xz 7zip fio iperf3` over slirp: 200 s.
  - **T5 pass**, on UFS `/vm`; HAMMER2 was not used.
    - Native `dd` 1 GB on `/vm`: write 225 MB/s, read 793 MB/s (cached).
    - Guest `cache=none,aio=threads`, measured with fio (1M qd4 direct
      libaio; 4k qd16 for 30 s) and `dd` 1 GB:

      | image | seq write | seq read | 4k randread | 4k randwrite | `dd` write (fsync) | `dd` read |
      |---|---|---|---|---|---|---|
      | raw | 113 MB/s | 79 MB/s | 397 IOPS | 343 IOPS | 40.8 MB/s | 81.7 MB/s |
      | qcow2 | 121 MB/s | 78 MB/s | 340 IOPS | 321 IOPS | 39.5 MB/s | 82.8 MB/s |

    - Integrity: 1 GB of urandom (sha256 `6d5c182b…299f`) matched in each check:
      - in the guest, on both disks;
      - on the host for raw, after poweroff;
      - in the guest for qcow2, after a reboot.
    - `qemu-img check` is clean.
  - **T7 pass** (`pi/t7-run.sh` and `pi/t7-guest.sh`, results in `results/t7.log`).
    - Setup:
      - fresh guest, smp 4 / 2 GB, booted to ssh in 381 s;
      - the recipes' steps run as root;
      - slirp forwards 3000 and 8080 to the Pi's loopback.
    - Times from the start of the script:

      | step | at | took |
      |---|---|---|
      | `apk add docker docker-cli-compose iptables ip6tables` | 183 s | 183 s |
      | dockerd 29.9.3 up | 252 s | 69 s |
      | `codeberg.org/forgejo/forgejo:11` pulled (256 MB) | 463 s | 211 s |
      | first HTTP 200 from forgejo | 629 s | 131 s after `docker run` |
      | `vaultwarden/server:1.37.2` pulled (403 MB) | 964 s | 335 s |
      | vaultwarden `/alive` 200 | 1007 s | 15 s after `docker run` |

    - Page loads, from the Pi through slirp (`fetch`, first try then warm):
      - forgejo `/`: 0.80 s, then 0.40 s;
      - forgejo `/explore/repos`: 0.93 s, then 0.48 s;
      - vaultwarden `/`: 0.23 s, then 0.18 s;
      - vaultwarden `/alive`: 0.14 s.
    - Memory:
      - container RSS: forgejo 126 MiB, vaultwarden 7.6 MiB;
      - guest used 319 MB, rest is cache; root fs at 1.1 GB of 3.6 GB;
      - QEMU RSS 2.5 GB (the guest's whole 2 GB is touched) at 22% CPU idle.
    - Temperature peaked at 68.2 °C during the pulls.
  - **T6, partial.**
    - The full setup (flynas0 bridge, pf NAT, dnsmasq) cannot be run on the Pi
      today, and §7 forbids sysctl changes:
      - there is no `flynas0`, and pf is disabled;
      - `net.inet.ip.forwarding=0`;
      - no dnsmasq is built.
    - So I tested slirp and an isolated host-only tap:
      - Pi side: `ifconfig tap0 create; ifconfig tap0 inet 10.77.0.1/24`;
      - QEMU: `-netdev tap,id=t0,ifname=tap0,script=no,downscript=no`;
      - guest: `ip addr add 10.77.0.2/24 dev eth1`.
    - slirp: DHCP 10.0.2.15, DNS, `apk update`/`add` and wget from the
      internet (~1.4 MB/s) all work.
    - The tap backend works both ways. `tap0` is destroyed afterwards.
    - Throughput was measured with `pi/tcpbench.py` in the guest (a Python
      socket loop) against `nc` on the Pi, 40 MB per run, MTU 1500, two runs.
      Busybox `nc` in the guest caps at ~1.2–1.5 MB/s by itself, so don't use
      it for this.

      | path | guest→host | host→guest |
      |---|---|---|
      | tap | 4.5–5.4 MB/s | 1.7–3.2 MB/s |
      | slirp | 3.1–3.8 MB/s | 3.9–4.1 MB/s |

    - tap at MTU 9000, guest→host: 8.75 MB/s.
    - The guest's internal loopback iperf3 does 31 MB/s, so the virtual NIC
      path is the limit, not the guest CPU alone.
    - RTT:
      - ping host→guest over tap: 1.8 ms min, 3.3 ms avg under load;
      - guest TCP srtt under load: 11–25 ms;
      - retransmits are negligible.
    - QEMU threads are not saturated during transfers (main loop ~23%,
      vCPUs 14–43%), so the path is latency-bound. One likely factor is the
      kernel bug below.
  - **Kernel bug** (MI code; evidence and patch in
    `tools/ports/qemu-pi/kernel/NOTES.md`):
    - `ppoll()` with fds and a 1 ms timeout sleeps ~10 ms. With 0 fds, or with
      `nanosleep`, it sleeps 1.0 ms.
    - `kern_kevent()` re-checks its deadline with the tick-granular
      `getnanouptime()`, so the precise systimer sleep just repeats until the
      next hardclock.
    - QEMU's main loop and all of its timers live in that ppoll. In the guest,
      `usleep 1000` takes ~6.7 ms.
    - Proposed fix: use `nanouptime()` when `KEVENT_TIMEOUT_PRECISE` is set.
      There is no reasonable QEMU-side workaround.
    - Separately, `pthread_cond_timedwait` (umtx) is also tick-based (1 ms
      becomes 20 ms), but QEMU only uses it for long waits.
  - **Answers for agent C.**
    - The edk2 code and vars files are both 64 MiB.
    - `-vga none` (and `-display none`) works on `virt`.
    - A seed made with `makefs -t cd9660 -o rockridge,label=CIDATA seed.iso dir`
      works as the NoCloud seed. Use the Pi's own `/usr/sbin/makefs`; the
      host's `tools/host/bin/makefs` is FFS-only. Attach it as
      `-drive if=virtio,format=raw,media=cdrom,readonly=on,file=seed.iso`.
      cloud-init logs "Detected DataSourceNoCloud … /dev/vdb".
    - The Alpine image's cloud-init sets `disable_root`, so a root key is
      forced to a "login as alpine" message. Use `alpine` plus `doas`; there
      is no sudo.
    - **Vars**: the image boots through the removable-media fallback. If the
      device set changes while a kept `vars.fd` is reused, edk2 stops in the
      UEFI shell. Re-copy `edk2-arm-vars.fd` whenever disks or NICs change.
    - Boot is ~6 min with cloud-init and ~3.5 min without. FlyNAS should
      disable cloud-init after provisioning, or accept ~4 min extra per boot.
  - Guests: at most one at a time. Max temperature seen was 68.2 °C (T7), so
    the guest never had to be stopped for heat.
- 2026-11-24, agent B, remeasured on kernel #69 (kevent precise-timeout fix
  b2b8e346dd). **#69 is a 2–3× regression for QEMU guests.** It is not in
  ppoll: QEMU's main loop now wakes about 1000 times a second, which raises
  BQL contention, and libthr's mutex loses waiters. Each lost wakeup costs a
  vCPU a tick (10–20 ms). Evidence and proposed libc/kernel fixes are in
  `tools/ports/qemu-pi/kernel/NOTES.md` §2. Logs: `results/k69-boot.log`,
  `results/k69-rerun.log`.

  | | #63/#68 | #69 | #69 + `ppollq.so` (ppoll timeouts back on 10 ms) |
  |---|---|---|---|
  | smp 4 kept-disk boot to ssh, cloud-init off | 196–205 s (median 200) | 607, 623 s (1 GB); 643 s (2 GB + tap) | 205 s (1 GB), 211 s (2 GB) |
  | guest `Mounting root: ok` | ~40 s | 165 s | 41 s |
  | T4 xz -6 -T1 / gzip -6 (smp 4, 2 GB) | 105.4 / 16.55 s | 219.4 / 24.41 s | 128.2 / 14.52 s |
  | T6 tap guest→host, MTU 1500, 40 MB | 4.5–5.4 MB/s | 1.42, 4.02 | 3.02, 5.34 |
  | T6 tap host→guest | 1.7–3.2 | not measured (guest ssh timed out) | 3.47, 2.38 |
  | T6 slirp guest→host | 3.1–3.8 | 2.17, 2.21 | 3.24, 3.54 |
  | T6 slirp host→guest | 3.9–4.1 | 2.04, 2.68 | 4.38, 4.16 |
  | ping host→guest over tap, idle (avg/max) | 3.3 / 6.9 ms (under load) | 7.2 / 49.8 ms | 27.3 / 259 ms |
  | in-guest `usleep 1000`, per call minus fork | ~6.7 ms | not measured (guest ssh timed out) | ~35 ms |

  - Natively, #69 ppoll is right: a pipe event wakes a waiter in ~12 µs
    (`pi/wakelat.c`); 1 ms, 50 ms and 1 s timeouts are exact. The §1 fix
    itself is correct.
  - The shim (`pi/ppollq.c`) is a diagnostic and does not fully restore
    #63: xz is 128 s against 105 s.
  - Recommendation: keep #69 and fix libthr (NOTES.md §2, fix 1). Or, as a
    stopgap, run the Pi at hz=1000. Until then the Pi's app VMs (T8) run
    2–3× slower than on #63.
- **2026-11-24, agent B, T8 (FlyNAS app VMs on the Pi, kernel #69): partial.**
  FlyNAS was reinstalled with `install.sh` and the runtime/QEMU tarballs (26 s).
  The admin, TOTP, `flynas.db` and `ssl/` were kept.
  `/usr/local/flynas/{images,vms}` are symlinks to `/vm/flynas/`.
  No `/etc` file changed (checked with cmp against `/vm/qemu-pi/etc-backup/`).
  The pf, forwarding, bridge and dnsmasq setup is all runtime state from `flynas-helper netbridge`.
  `tools/uitest/test-pi-vms.mjs` drives it through the UI.
  - **Works:**
    - TOTP login;
    - `/api/apps` reports `host.available`, accel tcg;
    - NAT network on and off (pf, forwarding, flynas0, dnsmasq all come up and are torn down cleanly);
    - Forgejo install takes 1 s;
    - VM start takes 3 s;
    - the guest gets a DHCP lease;
    - pf rdr `:20001 → 10.77.0.101:3000`;
    - stop and delete through the API;
    - on the first run the UI Stop/Start buttons also worked.
  - **Fails:** no HTTP 200, because Docker never comes up usefully under TCG on #69.
    - Run 1 (guest start 12:52) reached `docker run` about 35 min in.
      It failed with "Cannot connect to the Docker daemon", because the recipe gave dockerd only 60 s.
      Both recipes now wait up to 600 s for dockerd and log the result, and up to 900 s for the app's HTTP.
    - Run 2 (13:30):
      - `installing docker` came at about +20 min;
      - `Starting Docker Daemon ... ok` at about +22 min;
      - then 43 min with no serial output and no image pull: the tap counters were flat, while the guest still answered ping and showed its ssh banner.
      - Most likely a `docker info` call that never returns, since it has no timeout, or a dockerd stalled by the #69 libthr mutex stalls (NOTES.md §2).
      - FlyNAS guests give no ssh access, so I couldn't confirm which.
      - Stopped and deleted at 65 min.
  - **Next:**
    - fix libthr, or use hz=1000 (NOTES.md §2), then rerun `test-pi-vms.mjs`;
    - the recipes now run `timeout 20 docker info`; this is deployed to the Pi but not yet tested in a guest.

- 2026-11-24, coordinator: the #69 slowdown is fixed.
  - **Two fixes:**
    - Fork cdf564b6bd fixes libthr, so a thread that has slept keeps the
      umtx waiting bit when it takes the lock (lost wakeups). It's
      installed on the Pi as `/lib/libc.so.8`; the old one is kept as
      `libc.so.8.pre-umtx`.
    - QEMU patch 0007 adds timer slack in `qemu_poll_ns`: on DragonFly,
      timed polls end on the next 4 ms boundary (`QEMU_TIMER_SLACK_US`;
      0 turns it off).
  - **Ruled out:** hz=1000 didn't help: boot 317 s on the stock libc,
    346 s on the patched one, xz about 195-200 s. So what remained after
    the libc fix wasn't tick-rounded sleeps but the cost of on-time
    main-loop wakeups under TCG.
  - **Slack quantum** (preload shim, patched libc, `results/q*-libcnew.log`):
    - 1 ms: boot 235 s, xz 184 s;
    - 4 ms: boot 190 s, xz 148 s.
  - **Final numbers** (`results/slack0007.log`, smp 4, no shim): boot 192 s,
    xz 118.5 s, gzip 15.9 s, tap 4.3-5.6 MB/s, slirp 2.9-6.1 MB/s, ping
    avg 2.4 ms / max 8 ms. For comparison, #68 was 200 s / 105 s /
    16.6 s, and #69 with no fixes was 607 s / 219 s / 24.4 s.
  - **Console noise:** "poll index 3 no-action … events=00000000" comes
    from QEMU passing `events=0` pollfds (`sys_generic.c` krateprintf). It's
    harmless.

- **2026-11-24, agent B, T8 rerun after the libthr + 0007 fixes: Forgejo and Vaultwarden both pass** with `tools/uitest/test-pi-vms.mjs`.
  - **Forgejo** (`results/t8-ui-run5.log`, 2 vCPU / 2048 MB, guest started 18:20:29):
    - docker installing at 18:28;
    - dockerd up at 18:32:39 (10 s after `rc-service docker start`);
    - pull done at 18:38:35 (the first layer finished at 18:34);
    - first 200 through `:20001` at 18:41:03 (**+20.6 min**);
    - OAuth source registered at 18:41:57;
    - browser SSO round trip OK at 18:42:04;
    - Stop OK, then Start → 200 again in 622 s;
    - Delete and NAT off OK.
  - **Vaultwarden** (`results/t8-ui-vw-run3.log`, **4 vCPU** / 1024 MB, guest started 19:50:42):
    - dockerd up at 20:01:52 (65 s);
    - pull done at 20:09:06;
    - first 200 at 20:09:51 (**+19.2 min**);
    - recipe reports "SSO: ENABLED (prevalidate issued a token)";
    - Stop/Start → 200 in 556 s;
    - Delete OK.
    - The two 1-vCPU attempts never got dockerd up within 15–20 min. QMP showed the vCPU at 100%, mostly in the guest kernel, and not halted. So app VMs on TCG now default to 4 vCPUs (`util/vmhost.lua` `app_cpus`); x86 is unchanged.
  - **Bugs found and fixed:**
    - `/usr/local/flynas/run` was 755 root, so `util/jwt.lua` could not stage openssl input there. Every PKCE token exchange failed with `invalid_grant`/`pkce`, and Forgejo bounced back to `/user/login`. `install.sh` now makes it 2770 root:flynas. This affects x86 installs too.
    - Without `external_url`, OIDC discovery fetched over the bridge advertised `http://10.77.0.1/api/oidc/authorize`, which a LAN browser can't reach. `oidc.lua` now falls back to `config.browser_base`, which records the admin's scheme://host at app install.
    - The recipes put docker in the OpenRC `boot` runlevel. There it refuses to start ("cannot start docker as networking would not start"), so apps never came back after a VM restart. It now goes in `default`; I verified this by rebooting an overlay copy of the forgepi disk.
    - The dockerd wait is now deadline-based: 20 min, with `timeout 90 docker info`.
