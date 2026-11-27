# Go on DragonFly arm64 (GOOS=dragonfly GOARCH=arm64)

Status 2026-11-27: feasibility study plus a working spike. A patched
**go1.27.4** cross-compiles static `dragonfly/arm64` binaries on the
x86 host. Those binaries run on the Pi 4 under our arm64 kernel (fork
`flynas/dragonfly`, branch `arm64`, kernel #14 of 2026-11-26):

- hello world runs.
- A stress program passes 8/8 checks.
- A `net/http` file server serves at GbE wire speed.
- The `-short` test suites of runtime, syscall, os/exec, os/signal, net,
  net/http, time, sync, internal/poll and strconv pass.

Files:

- `tools/goport/go1.27.4-dragonfly-arm64.patch`: the Go patch (git
  format-patch, applies to the go1.27.4 tag).
- `tools/goport/build.sh WORKDIR`: clones go1.27.4, applies the patch,
  fetches the go1.27.4 linux-amd64 bootstrap and runs make.bash (about 5
  min under flock).
- `tools/goport/kernel-cntkctl-el0vcten.patch`: the kernel fix that Go
  1.27 needs (§2.8). Applied to the fork and running on the Pi since
  2026-11-27 (kernel #15); the Go patch no longer carries a workaround.
- `tools/goport/tests/{stress,fsrv}.go`: the spike programs.

Use:

    tools/goport/build.sh $W
    PATH=$W/go-src/bin:$PATH GOOS=dragonfly GOARCH=arm64 CGO_ENABLED=0 \
        go build -o prog .

## 1. What a GOOS/GOARCH pair needs (inventory)

Go supports DragonFly only on amd64. FreeBSD, NetBSD and OpenBSD also
have arm64. Go 1.27.4 has 35 tracked dragonfly-specific files. Most of
them are MI to DragonFly (`os_dragonfly.go`, `syscall_dragonfly.go`,
`os/*_dragonfly.go`, `net`, `internal/routebsd`, `internal/syscall/unix`,
`mime`) and needed no change.

The arm64 work is two kinds of change: per-arch files (new) and
GOOS/GOARCH tables (one-line edits).

| Area | File | What it took |
|---|---|---|
| runtime | `sys_dragonfly_arm64.s` (new, ~480 lines) | `sys_dragonfly_amd64.s` translated with `sys_freebsd_arm64.s` as the style template: umtx_sleep/wakeup, lwp_create/lwp_start, extexit(EXTEXIT_LWP), mmap with the DragonFly `pad` argument, pipe2 returning both fds in x0/x1, clock_gettime, kqueue/kevent, sigaction, sigtramp, etc. |
| runtime | `defs_dragonfly_arm64.go` (new) | Copy of amd64. Only `mcontext`/`ucontext` differ, rewritten from `sys/cpu/aarch64/include/ucontext.h` |
| runtime | `signal_dragonfly_arm64.go` (new) | `signal_freebsd_arm64.go` with our mcontext field names (`mc_x[]`, `mc_lr`, `mc_sp`, `mc_elr`) |
| runtime | `rt0_dragonfly_arm64.s`, `os_dragonfly_arm64.go` (new) | Same as FreeBSD: x0 points to argc/argv; cputicks = nanotime |
| runtime | `signal_arm64.go`, `tls_arm64.h` | Add dragonfly to the GOOS list; TLS via TPIDR_EL0 (only matters for cgo) |
| syscall | `asm_dragonfly_arm64.s` | `asm_freebsd_arm64.s` unchanged: same SVC ABI |
| syscall | `syscall_dragonfly_arm64.go`, `z{errors,syscall,sysnum,types}_dragonfly_arm64.go` | Copies of amd64 with the build tags changed. Valid because the machine typedefs are identical (§2.9). They should be regenerated properly later (§3.2) |
| x/sys/unix (cmd/vendor) | same 5 files plus `asm_bsd_arm64.s` tag | Needed for the native toolchain (`go build cmd` cross-compiles cleanly). Third-party programs need the same files in their `golang.org/x/sys` (e.g. logrus pulls in x/sys/unix on BSD) |
| platform tables | `internal/platform/zosarch.go`, `cmd/dist/build.go` | Add `dragonfly/arm64`, cgo off for now |
| linker | `cmd/link/internal/arm64/obj.go` | Add `Hdragonfly` to the ELF headtype case. The dynamic linker path was the placeholder `"XXX"`; set it to `/libexec/ld-elf.so.2` (exists on the Pi; `/usr/libexec/ld-elf.so.2` is a symlink to it) |
| ELF brand | nothing | Go writes EI_OSABI=0 with no note for dragonfly. Our kernel accepts that through the brand list (`sys/cpu/aarch64/misc/elf_machdep.c:68-78`, `.brand = ELFOSABI_NONE`, `.machine = EM_AARCH64`) |
| cmd/internal/obj/arm64 | nothing | No OS-specific code in the arm64 assembler/obj (the x86 one has per-OS TLS cases) |
| internal/cpu | nothing (falls to `cpu_arm64_other.go`) | No CPU feature detection, see §2.10 |

`go vet -asmdecl runtime syscall` is clean. `go build std` and
`go build cmd` succeed for dragonfly/arm64.

Hand-written code is about 600 lines: the runtime asm, defs, signal glue
and rt0. The patch adds 8858 lines in total, mostly the copied z-files.

## 2. Kernel ABI check (fork working tree at e27cde7f48)

### 2.1 System calls

The ABI is the same as FreeBSD/arm64, so `asm_freebsd_arm64.s` works
unchanged.

- Calling convention: `svc #0`, number in x8, args in x0-x7. Results come
  back in x0/x1. On error, x0 holds the errno and PSTATE.C is set
  (`platform/arm64/aarch64/trap.c:57-59`, number read at `:687`, result
  and carry handling at `:764-786`).
- Arguments beyond 8 are copied in from the user stack (`:697-702`).
  DragonFly's 7-argument mmap (`pad` before `pos`) and sendfile fit in
  registers.
- ERESTART backs ELR up by 4 (`:772`).
- The fork child gets x0=0 with C clear (`:903-905`), which is what
  `forkAndExecInChild` expects.
- Syscall numbers come from the MI `sys/kern/syscalls.master` with no
  arch conditionals, so `zsysnum` is identical to amd64.

### 2.2 Process entry

`exec_setregs` sets x0 to the stack (argc, argv, envp), x1=0 and
x2=ps_strings, and clears TPIDR_EL0
(`platform/arm64/aarch64/machdep.c:1034-1060`). This is the same as
FreeBSD, so rt0 is a copy.

### 2.3 Threads

Go on DragonFly uses raw `lwp_create(struct lwp_params *)` (syscall 495)
and `extexit(EXTEXIT_LWP)`, not libc. `cpu_prepare_lwp` sets
ELR=`lwp_func`, SP=`lwp_stack`, x0=`lwp_arg` and LR=0
(`platform/arm64/aarch64/vm_machdep.c:141-157`). `lwp_start` loads g from
`m->g0` and calls mstart.

Without cgo, arm64 Go keeps g in R28 and never touches TLS, so no
`settls` is needed. (amd64 needs it, which is why
`sys_dragonfly_amd64.s` calls set_tls_area.)

`set_tls_area` slot 0 is loaded into TPIDR_EL0 and saved in the pcb
(`platform/arm64/aarch64/tls.c:62-147`). That is all cgo would need.

### 2.4 Locks

The runtime futex is `umtx_sleep(addr, val, timeout_us)` /
`umtx_wakeup(addr, n)`. Both are MI and need no arch work.

### 2.5 Signals

`sendsig` (`machdep.c:1214-1302`):

- Saves x0-x29, lr, sp, elr, spsr and FP/SIMD in the frame.
- Calls the handler as (x0=sig, x1=&siginfo when SA_SIGINFO, x2=&ucontext,
  x3=far) with x8=handler.
- The trampoline `sigtramp.s` does `blr x8`, then `sigreturn(&uc)`.
- Honors sigaltstack and SA_ONSTACK (`machdep.c:1243`).
- Leaves R28 (Go's g) untouched.

`sys_sigreturn` (`machdep.c:1313-1360`) restores the GPRs, SP, ELR and
FP state from the user-modified context. Go's async preemption depends
on that: it rewrites PC, LR and SP in the context. The spike exercises
it, and it works.

### 2.6 Struct layouts

The `mcontext_t` is our own layout, not FreeBSD's `mc_gpregs`/`mc_fpregs`:

| Field | Offset |
|---|---|
| `mc_onstack` | 0 |
| `mc_x[30]` | 8 |
| `mc_lr` | 248 |
| `mc_sp` | 256 |
| `mc_elr` | 264 |
| `mc_spsr` | 272 |
| `mc_len` .. `mc_unused[10]` | 280 |
| `mc_fpregs[64]` | 336 |
| size | 864 |

`ucontext_t` has `uc_mcontext` at 16 (no 64-byte padding as on amd64),
`uc_link` at 880, `uc_stack` at 888, and size 944.

These numbers were verified by compiling `offsetof`/`sizeof` probes with
the cross cc (`tools/host/ubin/cc`, aarch64-unknown-dragonfly, our
sysroot) and reading them back with `llvm-nm -S`. The Go structs in
`defs_dragonfly_arm64.go` match.

The MI structs (all from the same probe) match what amd64 Go assumes:

| Struct | Size | Notes |
|---|---|---|
| stat | 128 | st_size at 80 |
| dirent | 272 | d_name at 16 |
| kevent | 32 | |
| sigaction | 32 | flags at 8, mask at 12 |
| siginfo | 80 | |
| stack_t | 24 | |
| lwp_params | 40 | |
| sigset | 16 | |
| timespec | 16 | |
| tls_info | 16 | |
| msghdr | 48 | |

### 2.7 Time

`clock_gettime` is a real syscall: there is no vdso. That is the same as
dragonfly/amd64 Go, which also calls the syscall for `nanotime`/`walltime`.
It costs some throughput in timer-heavy code, which was not measured. A
vdso-style fast path would need EL0 counter access (§2.8) plus a shared
timehands page.

### 2.8 Finding: EL0 cannot read the generic timer

The kernel never writes CNTKCTL_EL1. On the Pi the firmware leaves it 0,
so `MRS CNTFRQ_EL0` / `MRS CNTVCT_EL0` at EL0 trap. The first hello-world
run died with

    SIGILL: illegal instruction PC=... instruction bytes: 0x1 0xe0 0x3b 0xd5   (mrs x1, cntfrq_el0)
    runtime.procyieldAsm  asm_arm64.s:715   <- lock2 <- chansend

Go 1.27's `procyield` measures its spin with the virtual counter on
**all** arm64 OSes, so this is a hard requirement.

- Linux and FreeBSD set EL0VCTEN.
- Fix: `kernel-cntkctl-el0vcten.patch` sets EL0VCTEN (and clears
  EL0PCTEN and the EL0 timer and event bits) per CPU in
  `gtimer_intr_enable()`. That function runs on the BSP and every AP via
  `initclocks_pcpu`.
- NVMM already saves and restores CNTKCTL_EL1 across the world switch
  (`dev/virtual/nvmm/aarch64/nvmm_aarch64_hypasm.S:85,131`), so guests
  cannot clobber the host value.
- Deployed 2026-11-27 (fork `4854f41e14`, Pi kernel #15). A static C test doing `mrs
  cntvct_el0` twice at EL0 printed a delta of 2 ticks (CNTFRQ 54 MHz);
  on #14 the same binary died with SIGILL. The YIELD-loop workaround in
  `asm_arm64.s` is dropped from the Go patch; the rebuilt hello and
  stress pass on #15 with `procyieldAsm` reading CNTVCT_EL0.

### 2.9 Machine types

`sys/cpu/{x86_64,aarch64}/include/{types,stdint}.h` have identical
typedef sets, and both are LP64 with 8-byte int64 alignment. That is why
the amd64 `ztypes`/`zsyscall` copies are correct.

The one semantic difference is that `char` is unsigned on aarch64. It
shows up only as `[N]int8` vs `[N]uint8` spellings in generated types,
which is harmless.

Pages are 4K. User VA is 47-bit (`platform/arm64/include/vmparam.h:115-118`,
`VM_MAX_USER_ADDRESS 0x0000800000000000`), the same as amd64, which fits
Go's arm64 48-bit heap assumptions.

### 2.10 CPU features

There is no MRS emulation for ID_AA64* at EL0 and no AT_HWCAP in the
auxv, so `internal/cpu` detects nothing (`cpu_arm64_other.go`).

On the Pi 4 this costs almost nothing:

- The Cortex-A72 (BCM2711) has no AES/SHA/PMULL crypto extensions.
- It is ARMv8.0, so it has no LSE atomics.
- Only CRC32 detection is lost (hash/crc32 falls back to the slicing
  table).

A later arm64 machine would want AT_HWCAP (cheap: fill it in
`dragonfly_fixup`) or MRS emulation.

### 2.11 Linking and libc

Go's dragonfly port uses raw syscalls, not libc, and links static by
default. Static binaries need nothing from the Pi userland.

The `net` and `os/user` packages force external linking only when cgo
is on: `cmd/link/internal/ld/lib.go:1202-1212` handles the DragonFly
`__thread errno`. With `CGO_ENABLED=0` the pure-Go resolver and user
lookup are used.

cgo would need four things:

1. A C toolchain for the target. The Pi has none: `cc` says
   `_CC undefined, see compilers.conf(5)`. Cross-cgo with
   `CC=tools/host/ubin/cc` and our sysroot is the realistic path.
2. `runtime/cgo/gcc_dragonfly_arm64.c` (thread start via pthread),
   modelled on `gcc_freebsd_arm64.c`.
3. External linking only (`mustLinkExternal` already says so for
   dragonfly), with lld.
4. The g-in-TLS slot via TPIDR_EL0 and our rtld's variant-I TLS. The
   rtld TLS bugs were fixed in the port (fork `f16e16bbe2`).

## 3. Effort estimate

The basis is the spike itself. The minimal port took about half a day
of agent time, including two make.bash runs (about 5 min each) and the
CNTVCT detour. All but ~600 lines of the patch are mechanical copies,
and the ABI matched FreeBSD/arm64 almost everywhere.

### 3.1 Minimal port: hello world and the net/http server

**Done (spike).** For an engineer redoing it from scratch with this
document: **1-2 engineer-days**, plus **0.5 day** to build, deploy and
verify the CNTKCTL kernel fix and drop the Go workaround (done
2026-11-27).

### 3.2 Passing most of all.bash: about 2-3 engineer-weeks with cgo, 1-1.5 without

| Task | Estimate |
|---|---|
| Regenerate the z-files properly (`mkerrors.sh`, `mksysnum_dragonfly.pl`, `cgo -godefs`) with the cross cc + sysroot. `mkerrors`' final C program must run on the Pi (cross-compile it static). Same for x/sys/unix (`GOOS=dragonfly GOARCH=arm64` entries in its `mkall.sh`) | 1 d |
| Native toolchain on the Pi (`GOOS=dragonfly GOARCH=arm64 ./bootstrap.bash` on the host, then `run.bash`/`dist test` on the Pi). GOROOT and TMPDIR belong on the USB SSDs or hammer2, not the SD card: the os `TestRootMulti*` tests ran over the 280 s limit on SD | 1 d |
| Triage the failures: os (§4), debug/elf, cmd/link dynamic and PIE paths for Hdragonfly/arm64 (`-buildmode=pie`, `c-archive` need `cmd/link/internal/arm64/asm.go` checks and `internal/platform` BuildModeSupported entries), runtime tests that spawn `go build` (all skipped in the spike), SIGPROF profiling (setitimer), core dumps, sigaltstack edge cases | 3-6 d |
| cgo (§2.11): gcc_dragonfly_arm64.c, TLS g slot, external linking with lld, test/cgo suites | 3-5 d |
| Kernel fixes the tests turn up (the CNTKCTL class of issue; AT_HWCAP if wanted) | 1-3 d |

The race detector and msan/asan are out of scope: no LLVM tsan runtime
for DragonFly.

### 3.3 Keeping it maintained

The patch touches few shared files:

- `zosarch.go`
- `cmd/dist/build.go`
- `cmd/link/internal/arm64/obj.go`
- `tls_arm64.h`
- `signal_arm64.go`
- the x/sys `asm_bsd_arm64.s` tag

Everything else is new files, which do not conflict. Rebasing per Go
release (2 a year) is **0.5-1 day**, including rerunning the test subset
on the Pi. The real ongoing cost is upstream changes to the dragonfly or
arm64 runtime that the new files must follow, as happened with 1.27's
procyield. Budget **3-5 days a year**.

Third-party code needs a patched `golang.org/x/sys` (a `replace`
directive or a vendored patch) until those files exist upstream. That
work repeats on every x/sys bump.

### 3.4 Upstreaming vs a private patch

Go's porting policy (go.dev/wiki/PortingPolicy) requires a named
maintainer or two and a LUCI builder that passes all.bash. A new port
lands behind a proposal, and a port loses support if its builder stays
broken.

None of that makes sense while DragonFly/arm64 exists only in our fork:

- No upstream DragonFly arm64 release exists.
- No CI machine exists apart from our Pi.
- dragonfly/amd64 itself has been on thin maintainer support.

Upstreaming the kernel port into DragonFly comes first. **Recommendation:
keep a private patch** (`tools/goport/`), rebased per Go release.

## 4. Spike results (Pi 4, 2026-11-27, kernel #14, static CGO_ENABLED=0 binaries)

- **hello**: `hello from dragonfly/arm64 on flynas, NumCPU=4`.
- **stress** (`tools/goport/tests/stress.go`): PASS on all 8 checks:
  - 64 goroutines with sha256 + GC
  - `time.Sleep(50ms)` = 51.2 ms
  - async preemption with GOMAXPROCS=1 against a spinning goroutine
    (sleep 10 ms woke after 11.6 ms)
  - SIGUSR1 via os/signal
  - nil dereference recovered as a panic
  - `exec.Command("/bin/echo")`
  - temp file I/O + stat
  - 32 `LockOSThread` threads
- **fsrv** (`tools/goport/tests/fsrv.go`, `http.FileServer`, 8 MB static
  binary): served a 64 MiB random file.
  - sha256 matched both locally and from the host.
  - One client: 116 MB/s.
  - 8 parallel clients: 512 MiB in 4.58 s (about 112 MB/s, GbE wire
    speed). sendfile path.
- **Without the workaround** (2026-11-27, kernel #15, toolchain rebuilt
  from the patch minus the `asm_arm64.s` hunk): hello and all 8 stress
  checks pass again (sleep 51.0 ms, preempt 11.4 ms).
- **std tests** (`go test -c` on the host, run on the Pi with `-short`
  and a minimal GOROOT for testdata):

| Package | Result |
|---|---|
| strconv, sync, syscall, time, internal/poll, os/signal, os/exec, net/http | PASS |
| net | PASS. The first run failed TestSendfile* only because `src/testdata` was not copied; with it, PASS |
| runtime | PASS with TestTracebackSystem skipped (it reads its own source path from the host). Tests that need `go build` on the target skip silently |
| os | FAIL: `TestRootMultiReadFile` (see below), and the run hit the 280 s timeout in the slow `TestRootMulti*` group on the SD card |

The os failure is not an arm64 problem. The test expects reading a
directory to fail, but read(2) on a UFS directory succeeds on DragonFly,
and the Pi root is UFS. It is MI DragonFly behaviour, presumably the
same on an amd64 UFS root.

Not tested:

- cgo
- `-buildmode=pie` / `c-archive` / plugins
- the native toolchain on the Pi (`go build` running on the Pi)
- the full (non-short) test suites
- profiling (SIGPROF)
- the Seafile Go fileserver itself (it needs x/sys/unix and a MySQL
  driver; with the x/sys files from the patch it should cross-build
  with CGO_ENABLED=0)

## 5. Recommendation

The port is cheap and works now for static, cgo-free Go servers. That
covers the motivating case (Go HTTP servers natively on the Pi instead of
in the Linux VM).

Next steps, in order:

1. ~~Apply and deploy `kernel-cntkctl-el0vcten.patch`, then drop the
   `asm_arm64.s` hunk.~~ Done 2026-11-27 (kernel #15).
2. Patch `golang.org/x/sys` and cross-build a real server (Seafile's
   fileserver) to find what third-party code needs.
3. Only if needed: regenerate the z-files and do cgo.

Keep the patch private. Upstreaming is blocked on DragonFly/arm64 itself
being upstream.
