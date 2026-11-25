/*
 * s2test: P2 exit test for the arm64 NVMM backend (docs/hypervisor.md §4).
 *
 * Raw /dev/nvmm ioctls, no libnvmm.  One machine, guest RAM at GPA 0,
 * the guest runs with its stage-1 MMU on (identity map, 1 GB blocks) so
 * every first touch walks stage 1 through stage 2.  Each test sets the
 * guest's registers, runs it from the top of the guest code, and reads
 * the result back from x0 at the HVC that ends the op.
 *
 *   s2test [-m MB] [-n ITER]
 *
 * Build: tools/nvmm-test/build.sh (static aarch64 DragonFly binary).
 */

#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <sys/time.h>
#include <err.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <dev/virtual/nvmm/nvmm.h>
#include <dev/virtual/nvmm/nvmm_ioctl.h>

/* Guest physical layout. */
#define	G_CODE		0x0000		/* guest_code */
#define	G_L1A		0x1000		/* stage-1 L1, vCPU 0 */
#define	G_VEC		0x2000		/* VBAR_EL1: every vector is hvc #0xee */
#define	G_L1B		0x3000		/* stage-1 L1, vCPU 1 */
#define	G_L2A		0x4000		/* VA 2 GB window, vCPU 0 */
#define	G_L2B		0x5000		/* ... vCPU 1 */
#define	G_WINA		0x200000	/* what vCPU 0 sees at VA 2 GB */
#define	G_WINB		0x400000	/* ... vCPU 1 */
#define	G_TEST		0x800000	/* the paged test area: to the end of RAM */
#define	VA_WIN		0x80000000UL
#define	G_MMIO		0x40001000UL	/* unmapped: VA = GPA, device memory */

/* Ops: x0 on entry; the HVC immediate that ends one is the op. */
#define	OP_WRITE	1	/* read then write (p ^ seed) every stride */
#define	OP_CHECK	2	/* x0 = mismatches of (p ^ seed) */
#define	OP_FP		3	/* x0 = bits of (double)x3 * 2 */
#define	OP_WFI		4	/* wfi, then hvc */
#define	OP_LOAD		5	/* x0 = *(uint64_t *)x1 */
#define	OP_NOP		9	/* hvc at once */
#define	HVC_VECTOR	0xee	/* the guest took an exception */

extern char guest_code[], guest_code_end[];
__asm__(
"	.text\n"
"	.balign 16\n"
"	.globl guest_code, guest_code_end\n"
"guest_code:\n"
"	cmp	x0, #1\n	b.eq	1f\n"
"	cmp	x0, #2\n	b.eq	2f\n"
"	cmp	x0, #3\n	b.eq	3f\n"
"	cmp	x0, #4\n	b.eq	4f\n"
"	cmp	x0, #5\n	b.eq	5f\n"
"	hvc	#9\n"
"1:	mov	x10, x1\n"
"10:	ldr	x12, [x10]\n"
"	eor	x11, x10, x3\n"
"	str	x11, [x10]\n"
"	add	x10, x10, x9\n"
"	cmp	x10, x2\n"
"	b.lo	10b\n"
"	mov	x0, #0\n"
"	hvc	#1\n"
"2:	mov	x10, x1\n"
"	mov	x0, #0\n"
"20:	ldr	x11, [x10]\n"
"	eor	x12, x10, x3\n"
"	cmp	x11, x12\n"
"	cinc	x0, x0, ne\n"
"	add	x10, x10, x9\n"
"	cmp	x10, x2\n"
"	b.lo	20b\n"
"	hvc	#2\n"
"3:	fmov	d0, x3\n"
"	fadd	d0, d0, d0\n"
"	fmov	x0, d0\n"
"	hvc	#3\n"
"4:	wfi\n"
"	hvc	#4\n"
"5:	ldr	x0, [x1]\n"
"	hvc	#5\n"
"guest_code_end:\n"
);

static int fd;
static struct nvmm_capability cap;
static int nfail, npass;

#define	CHECK(cond, ...) do {						\
	if (cond) { npass++; } else {					\
		nfail++; printf("FAIL %s:%d: ", __func__, __LINE__);	\
		printf(__VA_ARGS__); printf("\n");			\
	}								\
} while (0)

struct vm {
	nvmm_machid_t	machid;
	struct nvmm_comm_page *comm[2];
	uint8_t		*ram;
	size_t		ramsz;
	uint64_t	nruns;
};

static double
now(void)
{
	struct timeval tv;

	gettimeofday(&tv, NULL);
	return tv.tv_sec + tv.tv_usec / 1e6;
}

static void
xioctl(unsigned long req, void *arg, const char *what)
{
	if (ioctl(fd, req, arg) == -1)
		err(1, "%s", what);
}

static uint64_t
hvc_insn(unsigned imm)
{
	return 0xd4000002u | (imm << 5);
}

/* Stage-1 tables: L1[0] = RAM (normal WB), L1[1] = MMIO (device), L1[2] =
 * the per-vCPU 2 MB window. */
static void
build_tables(struct vm *vm)
{
	uint64_t *l1a = (uint64_t *)(vm->ram + G_L1A);
	uint64_t *l1b = (uint64_t *)(vm->ram + G_L1B);
	uint64_t *l2a = (uint64_t *)(vm->ram + G_L2A);
	uint64_t *l2b = (uint64_t *)(vm->ram + G_L2B);
	uint32_t *vec = (uint32_t *)(vm->ram + G_VEC);
	const uint64_t af = 1UL << 10, ish = 3UL << 8;
	int i;

	l1a[0] = 0x00000000UL | af | ish | (0 << 2) | 1;	/* block */
	l1a[1] = 0x40000000UL | af | (1 << 2) | 1 | (3UL << 53); /* XN */
	l1a[2] = G_L2A | 3;					/* table */
	memcpy(l1b, l1a, 4096);
	l1b[2] = G_L2B | 3;
	l2a[0] = G_WINA | af | ish | 1;
	l2b[0] = G_WINB | af | ish | 1;
	for (i = 0; i < 0x800 / 4; i++)
		vec[i] = hvc_insn(HVC_VECTOR);
	memcpy(vm->ram + G_CODE, guest_code, guest_code_end - guest_code);
}

static void
vm_create(struct vm *vm, size_t ramsz, int nvcpu)
{
	struct nvmm_ioc_machine_create mc;
	struct nvmm_ioc_vcpu_create vc;
	struct nvmm_ioc_hva_map hm;
	struct nvmm_ioc_gpa_map gm;
	int i;

	memset(vm, 0, sizeof(*vm));
	memset(&mc, 0, sizeof(mc));
	memset(&vc, 0, sizeof(vc));	/* vc.comm is a placement hint */
	xioctl(NVMM_IOC_MACHINE_CREATE, &mc, "machine_create");
	vm->machid = mc.machid;
	for (i = 0; i < nvcpu; i++) {
		vc.machid = vm->machid;
		vc.cpuid = i;
		vc.comm = NULL;
		xioctl(NVMM_IOC_VCPU_CREATE, &vc, "vcpu_create");
		vm->comm[i] = vc.comm;
	}
	vm->ramsz = ramsz;
	vm->ram = mmap(NULL, ramsz, PROT_READ | PROT_WRITE,
	    MAP_ANON | MAP_PRIVATE, -1, 0);
	if (vm->ram == MAP_FAILED)
		err(1, "mmap");
	hm.machid = vm->machid;
	hm.hva = (uintptr_t)vm->ram;
	hm.size = ramsz;
	hm.flags = 0;
	xioctl(NVMM_IOC_HVA_MAP, &hm, "hva_map");
	gm.machid = vm->machid;
	gm.hva = (uintptr_t)vm->ram;
	gm.gpa = 0;
	gm.size = ramsz;
	gm.prot = PROT_READ | PROT_WRITE | PROT_EXEC;
	xioctl(NVMM_IOC_GPA_MAP, &gm, "gpa_map");
	build_tables(vm);
}

static void
vm_destroy(struct vm *vm)
{
	struct nvmm_ioc_machine_destroy md;

	md.machid = vm->machid;
	xioctl(NVMM_IOC_MACHINE_DESTROY, &md, "machine_destroy");
	munmap(vm->ram, vm->ramsz);
}

static struct nvmm_aarch64_state *
getstate(struct vm *vm, int cpu, uint64_t flags)
{
	struct nvmm_ioc_vcpu_getstate gs;

	vm->comm[cpu]->state_wanted = flags;
	gs.machid = vm->machid;
	gs.cpuid = cpu;
	xioctl(NVMM_IOC_VCPU_GETSTATE, &gs, "getstate");
	return &vm->comm[cpu]->state;
}

/* Stage the MMU-on, EL1h-at-guest_code state for a run of op. */
static void
setup_op(struct vm *vm, int cpu, uint64_t op, uint64_t a, uint64_t b,
    uint64_t seed, uint64_t stride)
{
	struct nvmm_aarch64_state *st;

	st = getstate(vm, cpu, NVMM_AARCH64_STATE_GPRS |
	    NVMM_AARCH64_STATE_SYSREGS);
	memset(st->gprs, 0, sizeof(st->gprs));
	st->gprs[0] = op;
	st->gprs[1] = a;
	st->gprs[2] = b;
	st->gprs[3] = seed;
	st->gprs[9] = stride;
	st->pc = G_CODE;
	st->pstate = 0x3c5;			/* DAIF, EL1h */
	st->sysregs[NVMM_AARCH64_SYS_MAIR] = 0x04ff;	/* 0: WB, 1: nGnRE */
	/* T0SZ 25 (39-bit VA), WB inner/outer, inner shareable, 4K,
	 * EPD1, IPS 40 bits. */
	st->sysregs[NVMM_AARCH64_SYS_TCR] = 25 | (1 << 8) | (1 << 10) |
	    (3 << 12) | (1UL << 23) | (2UL << 32);
	st->sysregs[NVMM_AARCH64_SYS_TTBR0] = cpu ? G_L1B : G_L1A;
	st->sysregs[NVMM_AARCH64_SYS_VBAR] = G_VEC;
	st->sysregs[NVMM_AARCH64_SYS_CPACR] = 3 << 20;	/* FPEN: no EL1 trap */
	/* RES1 | M | C | I */
	st->sysregs[NVMM_AARCH64_SYS_SCTLR] = 0x30d00800 | 1 | (1 << 2) |
	    (1 << 12);
	st->sysregs[NVMM_AARCH64_SYS_SP_EL1] = G_TEST - 16;
	vm->comm[cpu]->state_commit = NVMM_AARCH64_STATE_GPRS |
	    NVMM_AARCH64_STATE_SYSREGS;
}

static void
run(struct vm *vm, int cpu, struct nvmm_vcpu_exit *exit)
{
	struct nvmm_ioc_vcpu_run r;

	do {
		r.machid = vm->machid;
		r.cpuid = cpu;
		xioctl(NVMM_IOC_VCPU_RUN, &r, "vcpu_run");
		vm->nruns++;
	} while (r.exit.reason == NVMM_VCPU_EXIT_NONE);
	*exit = r.exit;
}

static void
dump_vector(struct vm *vm, int cpu)
{
	struct nvmm_aarch64_state *st;

	st = getstate(vm, cpu, NVMM_AARCH64_STATE_SYSREGS);
	printf("  guest exception: ESR_EL1 %#lx ELR_EL1 %#lx FAR_EL1 %#lx\n",
	    st->sysregs[NVMM_AARCH64_SYS_ESR],
	    st->sysregs[NVMM_AARCH64_SYS_ELR_EL1],
	    st->sysregs[NVMM_AARCH64_SYS_FAR]);
}

/* Run op to its HVC; returns x0, or ~0 after reporting the wrong exit. */
static uint64_t
do_op(struct vm *vm, int cpu, uint64_t op, uint64_t a, uint64_t b,
    uint64_t seed, uint64_t stride)
{
	struct nvmm_vcpu_exit exit;

	setup_op(vm, cpu, op, a, b, seed, stride);
	run(vm, cpu, &exit);
	if (exit.reason != NVMM_VCPU_EXIT_HVC || exit.u.hvc.imm != op) {
		printf("  op %lu: exit %#lx imm %#x pc %#lx", op, exit.reason,
		    exit.u.hvc.imm, exit.exitstate.pc);
		if (exit.reason == NVMM_VCPU_EXIT_MEMORY)
			printf(" gpa %#lx prot %d esr %#lx", exit.u.mem.gpa,
			    exit.u.mem.prot, exit.u.mem.esr);
		if (exit.reason == NVMM_VCPU_EXIT_INVALID)
			printf(" esr %#lx far %#lx hpfar %#lx", exit.u.inv.esr,
			    exit.u.inv.far, exit.u.inv.hpfar);
		printf("\n");
		if (exit.reason == NVMM_VCPU_EXIT_HVC &&
		    exit.u.hvc.imm == HVC_VECTOR)
			dump_vector(vm, cpu);
		return ~0UL;
	}
	return getstate(vm, cpu, NVMM_AARCH64_STATE_GPRS)->gprs[0];
}

static size_t
host_check(struct vm *vm, uint64_t seed, size_t stride)
{
	size_t p, bad = 0;

	for (p = G_TEST; p < vm->ramsz; p += stride)
		if (*(uint64_t *)(vm->ram + p) != (p ^ seed))
			bad++;
	return bad;
}

static void
host_fill(struct vm *vm, uint64_t seed, size_t stride)
{
	size_t p;

	for (p = G_TEST; p < vm->ramsz; p += stride)
		*(uint64_t *)(vm->ram + p) = p ^ seed;
}

/* Guest writes all of RAM (one word a page), host sees it; host writes,
 * guest sees it.  The first pass faults every page in through stage 2. */
static void
test_ram(struct vm *vm)
{
	size_t npg = (vm->ramsz - G_TEST) / 4096, end;
	uint64_t r;
	double t;

	t = now();
	r = do_op(vm, 0, OP_WRITE, G_TEST, vm->ramsz, 0x5a5a000000000000, 4096);
	t = now() - t;
	CHECK(r == 0, "guest write pass: %#lx", r);
	printf("  guest touched %zu pages in %.3f s (%.1f us/page, %lu runs)\n",
	    npg, t, t * 1e6 / npg, vm->nruns);
	CHECK(host_check(vm, 0x5a5a000000000000, 4096) == 0,
	    "host sees %zu wrong words", host_check(vm, 0x5a5a000000000000,
	    4096));
	host_fill(vm, 0xa5a5000000000000, 4096);
	r = do_op(vm, 0, OP_CHECK, G_TEST, vm->ramsz, 0xa5a5000000000000, 4096);
	CHECK(r == 0, "guest sees %#lx wrong words", r);
	/* Again, every cache line of up to 4 MB: no faults now. */
	end = vm->ramsz < G_TEST + (4 << 20) ? vm->ramsz : G_TEST + (4 << 20);
	r = do_op(vm, 0, OP_WRITE, G_TEST, end, 0x77, 64);
	CHECK(r == 0, "dense write: %#lx", r);
	r = do_op(vm, 0, OP_CHECK, G_TEST, end, 0x77, 64);
	CHECK(r == 0, "dense check: %#lx", r);
}

static void
test_exits(struct vm *vm)
{
	struct nvmm_vcpu_exit exit;
	struct nvmm_aarch64_state *st;
	volatile double h = 1.25;
	uint64_t r, bits;
	double d;
	int rt;

	/* FP: the first use traps and turns on switching; the host's own
	 * FP registers survive. */
	d = 1.5;
	memcpy(&bits, &d, 8);
	h = h * 3;
	r = do_op(vm, 0, OP_FP, 0, 0, bits, 0);
	memcpy(&d, &r, 8);
	CHECK(d == 3.0, "guest fp: %g", d);
	h = h * 2;
	CHECK(h == 7.5, "host fp: %g", h);
	r = do_op(vm, 0, OP_FP, 0, 0, bits, 0);
	memcpy(&d, &r, 8);
	CHECK(d == 3.0, "guest fp again: %g", d);

	/* WFI: HALTED past the wfi, then on to the HVC. */
	setup_op(vm, 0, OP_WFI, 0, 0, 0, 0);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_HALTED, "wfi exit %#lx",
	    exit.reason);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_HVC && exit.u.hvc.imm == OP_WFI,
	    "after wfi: %#lx", exit.reason);

	/* MMIO: a load from unmapped GPA comes out as EXIT_MEMORY with the
	 * syndrome; emulate it (Rt from ESR.SRT) and step past. */
	setup_op(vm, 0, OP_LOAD, G_MMIO + 0x18, 0, 0, 0);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_MEMORY &&
	    exit.u.mem.gpa == G_MMIO + 0x18 &&
	    exit.u.mem.prot == PROT_READ && (exit.u.mem.esr & (1UL << 24)),
	    "mmio exit %#lx gpa %#lx prot %d esr %#lx", exit.reason,
	    exit.u.mem.gpa, exit.u.mem.prot, exit.u.mem.esr);
	if (exit.reason == NVMM_VCPU_EXIT_MEMORY) {
		rt = (exit.u.mem.esr >> 16) & 0x1f;
		st = getstate(vm, 0, NVMM_AARCH64_STATE_GPRS);
		st->gprs[rt] = 0x1234abcd;
		st->pc += 4;
		vm->comm[0]->state_commit = NVMM_AARCH64_STATE_GPRS;
		run(vm, 0, &exit);
		CHECK(exit.reason == NVMM_VCPU_EXIT_HVC &&
		    getstate(vm, 0, NVMM_AARCH64_STATE_GPRS)->gprs[0] ==
		    0x1234abcd, "mmio emulated load");
	}
}

/* Remap a GPA page under the guest: it must see the new page at once
 * (stage-2 TLBI by IPA). */
static void
test_remap(struct vm *vm)
{
	struct nvmm_ioc_hva_map hm;
	struct nvmm_ioc_gpa_map gm;
	struct nvmm_ioc_gpa_unmap gu;
	struct nvmm_vcpu_exit exit;
	uint8_t *alt;
	uint64_t gpa = G_TEST + 0x10000, r;
	int i;

	alt = mmap(NULL, 65536, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
	    -1, 0);
	hm.machid = vm->machid;
	hm.hva = (uintptr_t)alt;
	hm.size = 65536;
	hm.flags = 0;
	xioctl(NVMM_IOC_HVA_MAP, &hm, "hva_map alt");
	for (i = 0; i < 65536; i += 8)
		*(uint64_t *)(alt + i) = (gpa + i) ^ 0xbeef;

	host_fill(vm, 0x1111, 8);
	r = do_op(vm, 0, OP_CHECK, gpa, gpa + 65536, 0x1111, 8);
	CHECK(r == 0, "before remap: %#lx", r);
	gu.machid = vm->machid;
	gu.gpa = gpa;
	gu.size = 65536;
	xioctl(NVMM_IOC_GPA_UNMAP, &gu, "gpa_unmap");
	gm.machid = vm->machid;
	gm.hva = (uintptr_t)alt;
	gm.gpa = gpa;
	gm.size = 65536;
	gm.prot = PROT_READ | PROT_WRITE;
	xioctl(NVMM_IOC_GPA_MAP, &gm, "gpa_map alt");
	r = do_op(vm, 0, OP_CHECK, gpa, gpa + 65536, 0xbeef, 8);
	CHECK(r == 0, "after remap the guest sees %#lx old words", r);

	/* Unmapped: MMIO. */
	xioctl(NVMM_IOC_GPA_UNMAP, &gu, "gpa_unmap alt");
	setup_op(vm, 0, OP_LOAD, gpa + 8, 0, 0, 0);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_MEMORY && exit.u.mem.gpa == gpa + 8,
	    "load from unmapped GPA: exit %#lx gpa %#lx", exit.reason,
	    exit.u.mem.gpa);
	/* Back to RAM. */
	gm.hva = (uintptr_t)vm->ram + gpa;
	gm.prot = PROT_READ | PROT_WRITE | PROT_EXEC;
	xioctl(NVMM_IOC_GPA_MAP, &gm, "gpa_map back");
	r = do_op(vm, 0, OP_CHECK, gpa, gpa + 65536, 0x1111, 8);
	CHECK(r == 0, "remapped RAM: %#lx", r);
}

/* Two vCPUs, same VMID and ASID, different stage-1 tables for the same
 * VA: each must always see its own window (the per-CPU flush). */
static void
test_vcpus(struct vm *vm, int iter)
{
	uint64_t ra, rb;
	int i, bad = 0;

	*(uint64_t *)(vm->ram + G_WINA) = 0xaaaa;
	*(uint64_t *)(vm->ram + G_WINB) = 0xbbbb;
	for (i = 0; i < iter; i++) {
		ra = do_op(vm, 0, OP_LOAD, VA_WIN, 0, 0, 0);
		rb = do_op(vm, 1, OP_LOAD, VA_WIN, 0, 0, 0);
		if (ra != 0xaaaa || rb != 0xbbbb) {
			if (bad++ < 3)
				printf("  iter %d: vcpu0 %#lx vcpu1 %#lx\n",
				    i, ra, rb);
		}
	}
	CHECK(bad == 0, "%d/%d vCPU window mixups", bad, iter);
}

/* Two machines, same GPA, different memory (different VMIDs). */
static void
test_machines(struct vm *a, int iter)
{
	struct vm b;
	uint64_t ra, rb;
	int i, bad = 0;

	vm_create(&b, 16 << 20, 1);
	*(uint64_t *)(a->ram + G_TEST) = 0xa0a0;
	*(uint64_t *)(b.ram + G_TEST) = 0xb0b0;
	for (i = 0; i < iter; i++) {
		ra = do_op(a, 0, OP_LOAD, G_TEST, 0, 0, 0);
		rb = do_op(&b, 0, OP_LOAD, G_TEST, 0, 0, 0);
		if (ra != 0xa0a0 || rb != 0xb0b0)
			bad++;
	}
	CHECK(bad == 0, "%d/%d machine mixups (machids %u %u)", bad, iter,
	    a->machid, b.machid);
	vm_destroy(&b);
}

/* fork(): guest memory is shared with the child (VM_INHERIT_SHARE), and
 * the parent's view stays the guest's after the child is gone. */
static void
test_fork(struct vm *vm)
{
	pid_t pid;
	int status;
	uint64_t r;

	host_fill(vm, 0x2222, 4096);
	pid = fork();
	if (pid == -1)
		err(1, "fork");
	if (pid == 0) {
		host_fill(vm, 0x3333, 4096);
		_exit(0);
	}
	waitpid(pid, &status, 0);
	r = do_op(vm, 0, OP_CHECK, G_TEST, vm->ramsz, 0x3333, 4096);
	CHECK(r == 0, "guest sees %#lx words not from the child", r);
	r = do_op(vm, 0, OP_WRITE, G_TEST, vm->ramsz, 0x4444, 4096);
	CHECK(r == 0 && host_check(vm, 0x4444, 4096) == 0,
	    "after fork, parent and guest disagree");
}

static void
test_latency(struct vm *vm, int iter)
{
	struct nvmm_vcpu_exit exit;
	double t;
	int i;

	setup_op(vm, 0, OP_NOP, 0, 0, 0, 0);
	run(vm, 0, &exit);
	t = now();
	for (i = 0; i < iter; i++) {
		/* The HVC leaves pc past itself: back up and rerun it. */
		getstate(vm, 0, NVMM_AARCH64_STATE_GPRS)->pc -= 4;
		vm->comm[0]->state_commit = NVMM_AARCH64_STATE_GPRS;
		run(vm, 0, &exit);
	}
	t = now() - t;
	CHECK(exit.reason == NVMM_VCPU_EXIT_HVC, "nop exit %#lx", exit.reason);
	printf("  userland HVC round trip: %.2f us (%d runs, with getstate)\n",
	    t * 1e6 / iter, iter);
}

int
main(int argc, char **argv)
{
	struct nvmm_ioc_capability c;
	struct vm vm;
	size_t mb = 256;
	int ch, iter = 1000, i;

	while ((ch = getopt(argc, argv, "m:n:")) != -1) {
		switch (ch) {
		case 'm': mb = strtoul(optarg, NULL, 0); break;
		case 'n': iter = atoi(optarg); break;
		default:
			fprintf(stderr, "usage: s2test [-m MB] [-n ITER]\n");
			return 2;
		}
	}
	if (mb < 16)
		errx(2, "-m: at least 16 MB");
	setvbuf(stdout, NULL, _IOLBF, 0);
	fd = open("/dev/nvmm", O_RDWR | O_CLOEXEC);
	if (fd == -1)
		err(1, "/dev/nvmm");
	xioctl(NVMM_IOC_CAPABILITY, &c, "capability");
	cap = c.cap;
	printf("nvmm v%u: state %u comm %u machines %u vcpus %u ram %#lx "
	    "ipa %u nlr %u\n", cap.version, cap.state_size, cap.comm_size,
	    cap.max_machines, cap.max_vcpus, cap.max_ram, cap.arch.ipa_bits,
	    cap.arch.gic_nlr);

	vm_create(&vm, mb << 20, 2);
	printf("machine %u, %zu MB\n", vm.machid, mb);
	printf("ram:\n");	test_ram(&vm);
	printf("exits:\n");	test_exits(&vm);
	printf("remap:\n");	test_remap(&vm);
	printf("vcpus:\n");	test_vcpus(&vm, iter);
	printf("machines:\n");	test_machines(&vm, iter / 10 + 1);
	printf("fork:\n");	test_fork(&vm);
	printf("latency:\n");	test_latency(&vm, iter * 10);
	vm_destroy(&vm);

	/* Machine churn: VMIDs come back clean. */
	for (i = 0; i < 20; i++) {
		vm_create(&vm, 16 << 20, 1);
		host_fill(&vm, i, 4096);
		if (do_op(&vm, 0, OP_CHECK, G_TEST, vm.ramsz, i, 4096) != 0)
			nfail++;
		vm_destroy(&vm);
	}
	npass++;

	printf("s2test: %d passed, %d failed: %s\n", npass, nfail,
	    nfail ? "FAIL" : "PASS");
	return nfail != 0;
}
