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
#include <math.h>
#include <time.h>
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
#define	G_VEC2		0x6000		/* VBAR for OP_TIMER: IRQ -> guest_irq */
#define	G_WINA		0x200000	/* what vCPU 0 sees at VA 2 GB */
#define	G_WINB		0x400000	/* ... vCPU 1 */
#define	G_TEST		0x800000	/* the paged test area: to the end of RAM */
#define	VA_WIN		0x80000000UL
#define	VA_ALL		(64UL << 30)	/* all of RAM, VA = VA_ALL + GPA */
#define	G_MMIO		0x40001000UL	/* unmapped: VA = GPA, device memory */

/* Ops: x0 on entry; the HVC immediate that ends one is the op. */
#define	OP_WRITE	1	/* read then write (p ^ seed) every stride */
#define	OP_CHECK	2	/* x0 = mismatches of (p ^ seed) */
#define	OP_FP		3	/* x0 = bits of (double)x3 * 2 */
#define	OP_WFI		4	/* wfi, then hvc */
#define	OP_LOAD		5	/* x0 = *(uint64_t *)x1 */
#define	OP_NOP		9	/* hvc at once */
#define	OP_PSCI		6	/* hvc #0, x0 = PSCI SYSTEM_OFF */
#define	OP_SYSREG	7	/* x0 = PMCR_EL0 (userland), x1 = ACTLR_EL1 */
#define	OP_IMPDEF	8	/* mrs of an IMPDEF register: UNDEF */
#define	OP_SETWAY	10	/* write, clean by set/way, check with MMU off */
#define	OP_TIMER	11	/* x2 ticks of period x1 off the vtimer */
#define	HVC_TICK	0x21	/* OP_TIMER's IRQ handler: lower the line */
#define	PSCI_SYSTEM_OFF	0x84000008UL
#define	HVC_VECTOR	0xee	/* the guest took an exception */

extern char guest_code[], guest_code_end[], guest_irq[];
__asm__(
"	.text\n"
"	.balign 16\n"
"	.globl guest_code, guest_code_end, guest_irq\n"
"guest_code:\n"
"	cmp	x0, #1\n	b.eq	1f\n"
"	cmp	x0, #2\n	b.eq	2f\n"
"	cmp	x0, #3\n	b.eq	3f\n"
"	cmp	x0, #4\n	b.eq	4f\n"
"	cmp	x0, #5\n	b.eq	5f\n"
"	cmp	x0, #6\n	b.eq	6f\n"
"	cmp	x0, #7\n	b.eq	7f\n"
"	cmp	x0, #8\n	b.eq	8f\n"
"	cmp	x0, #10\n	b.eq	10f\n"
"	cmp	x0, #11\n	b.eq	11f\n"
"	hvc	#9\n"
"1:	mov	x10, x1\n"
"19:	ldr	x12, [x10]\n"
"	eor	x11, x10, x3\n"
"	str	x11, [x10]\n"
"	add	x10, x10, x9\n"
"	cmp	x10, x2\n"
"	b.lo	19b\n"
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
"6:	movz	x0, #0x0008\n"
"	movk	x0, #0x8400, lsl #16\n"
"	hvc	#0\n"
"7:	mov	x1, #0xdead\n"
"	mrs	x0, pmcr_el0\n"
"	mrs	x1, actlr_el1\n"
"	hvc	#7\n"
"8:	mrs	x0, s3_1_c15_c2_0\n"
"	hvc	#8\n"
/* OP_SETWAY: pattern every line of [x1, x2), clean and invalidate every
 * data cache level to the point of coherency by set/way (as Linux's
 * __flush_dcache_all), then read it back with the MMU (and so the cache)
 * off: x0 = mismatches. */
"10:	mov	x10, x1\n"
"100:	eor	x11, x10, x3\n"
"	str	x11, [x10]\n"
"	add	x10, x10, #64\n"
"	cmp	x10, x2\n"
"	b.lo	100b\n"
"	dsb	sy\n"
"	mrs	x10, clidr_el1\n"
"	ubfx	x11, x10, #24, #3\n"
"	lsl	x11, x11, #1\n"
"	cbz	x11, 109f\n"
"	mov	x12, #0\n"
"101:	add	x13, x12, x12, lsr #1\n"
"	lsr	x14, x10, x13\n"
"	and	x14, x14, #7\n"
"	cmp	x14, #2\n"
"	b.lt	108f\n"
"	msr	csselr_el1, x12\n"
"	isb\n"
"	mrs	x14, ccsidr_el1\n"
"	and	x15, x14, #7\n"
"	add	x15, x15, #4\n"
"	ubfx	x16, x14, #3, #10\n"
"	clz	w17, w16\n"
"	ubfx	x5, x14, #13, #15\n"
"102:	mov	x4, x16\n"
"103:	lsl	x6, x4, x17\n"
"	orr	x7, x12, x6\n"
"	lsl	x6, x5, x15\n"
"	orr	x7, x7, x6\n"
"	dc	cisw, x7\n"
"	subs	x4, x4, #1\n"
"	b.ge	103b\n"
"	subs	x5, x5, #1\n"
"	b.ge	102b\n"
"108:	add	x12, x12, #2\n"
"	cmp	x11, x12\n"
"	b.gt	101b\n"
"109:	dsb	sy\n"
"	isb\n"
"	mrs	x5, sctlr_el1\n"
"	bic	x4, x5, #1\n"
"	bic	x4, x4, #4\n"
"	msr	sctlr_el1, x4\n"
"	isb\n"
"	mov	x0, #0\n"
"	mov	x10, x1\n"
"104:	ldr	x11, [x10]\n"
"	eor	x12, x10, x3\n"
"	cmp	x11, x12\n"
"	cinc	x0, x0, ne\n"
"	add	x10, x10, #64\n"
"	cmp	x10, x2\n"
"	b.lo	104b\n"
"	msr	sctlr_el1, x5\n"
"	isb\n"
"	hvc	#10\n"
/* OP_TIMER: the vtimer every x1 ticks (CVAL += x1: no drift), x2 ticks,
 * then x0 = ticks, x8 = the latest a tick was handled, in counter ticks.
 * x3 != 0: spin instead of wfi. */
"11:	mrs	x4, cntvct_el0\n"
"	add	x4, x4, x1\n"
"	msr	cntv_cval_el0, x4\n"
"	mov	x4, #1\n"
"	msr	cntv_ctl_el0, x4\n"
"	mov	x7, #0\n"
"	mov	x8, #0\n"
"	msr	daifclr, #2\n"
"110:	cbnz	x3, 111f\n"
"	wfi\n"
"111:	cmp	x7, x2\n"
"	b.lo	110b\n"
"	msr	daifset, #2\n"
"	msr	cntv_ctl_el0, xzr\n"
"	mov	x0, x7\n"
"	hvc	#11\n"
"guest_irq:\n"
"	mrs	x12, cntvct_el0\n"
"	mrs	x13, cntv_cval_el0\n"
"	sub	x14, x12, x13\n"
"	cmp	x14, x8\n"
"	csel	x8, x14, x8, hi\n"
"	add	x13, x13, x1\n"
"	msr	cntv_cval_el0, x13\n"
"	add	x7, x7, #1\n"
"	hvc	#0x21\n"
"	eret\n"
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
	for (i = 0; i < 64 && ((size_t)i << 30) < vm->ramsz; i++)
		l1a[64 + i] = ((uint64_t)i << 30) | af | ish | 1;
	memcpy(l1b, l1a, 4096);
	l1b[2] = G_L2B | 3;
	l2a[0] = G_WINA | af | ish | 1;
	l2b[0] = G_WINB | af | ish | 1;
	for (i = 0; i < 0x800 / 4; i++)
		vec[i] = hvc_insn(HVC_VECTOR);
	/* G_VEC2: the same, but IRQ from EL1h (0x280) branches to guest_irq. */
	vec = (uint32_t *)(vm->ram + G_VEC2);
	for (i = 0; i < 0x800 / 4; i++)
		vec[i] = hvc_insn(HVC_VECTOR);
	vec[0x280 / 4] = 0x14000000u | ((((long)(guest_irq - guest_code) -
	    (G_VEC2 + 0x280)) / 4) & 0x3ffffff);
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

/*
 * Memory pressure: the guest fills its RAM, a child touches hog MB so the
 * pageout daemon pushes guest pages to swap (unmapping them from stage 2
 * through pmap_remove and the stage-2 TLBI), then the guest and the host
 * both check every page.
 */
static void
test_pressure(struct vm *vm, size_t hogmb, int rounds)
{
	size_t hog = hogmb << 20, i;
	uint64_t r, seed;
	double t;
	pid_t pid;
	int status, n;

	for (n = 0; n < rounds; n++) {
		/* Through VA_ALL: the guest writes (VA_ALL | gpa) ^ seed. */
		seed = 0x3c3c000000000000UL + n;
		t = now();
		r = do_op(vm, 0, OP_WRITE, VA_ALL + G_TEST, VA_ALL + vm->ramsz,
		    seed, 4096);
		CHECK(r == 0, "round %d: guest write: %#lx", n, r);
		printf("  round %d: guest wrote %zu MB in %.2f s\n", n,
		    (vm->ramsz - G_TEST) >> 20, now() - t);
		t = now();
		if ((pid = fork()) == 0) {
			volatile uint8_t *p = malloc(hog);
			uint64_t sum = 0;

			if (p == NULL)
				_exit(3);
			for (i = 0; i < hog; i += 4096)
				p[i] = (uint8_t)(i >> 12);
			for (i = 0; i < hog; i += 4096)
				sum += p[i];
			_exit(sum == 0 ? 4 : 0);
		}
		if (pid == -1)
			err(1, "fork");
		waitpid(pid, &status, 0);
		CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		    "round %d: hog status %#x", n, status);
		printf("  round %d: hog touched %zu MB in %.2f s\n", n, hogmb,
		    now() - t);
		t = now();
		r = do_op(vm, 0, OP_CHECK, VA_ALL + G_TEST, VA_ALL + vm->ramsz,
		    seed, 4096);
		CHECK(r == 0, "round %d: guest sees %#lx wrong pages", n, r);
		printf("  round %d: guest checked in %.2f s (%lu runs so far)\n",
		    n, now() - t, vm->nruns);
		CHECK(host_check(vm, seed ^ VA_ALL, 4096) == 0,
		    "round %d: host check", n);
	}
}

/* ---- P3: exits, events, the vtimer ---- */

#define	SR_KEY(esr)	((esr) & 0x3ffc1eUL)
#define	SR_ENC(op0, op1, crn, crm, op2)					\
	(((uint64_t)(op0) << 20) | ((uint64_t)(op2) << 17) |		\
	 ((uint64_t)(op1) << 14) | ((uint64_t)(crn) << 10) |		\
	 ((uint64_t)(crm) << 1))
#define	PMCR_FAKE	0x41023000UL

static void
set_irq(struct vm *vm, int cpu, int level)
{
	struct nvmm_aarch64_state *st;

	st = getstate(vm, cpu, NVMM_AARCH64_STATE_INTR);
	st->intr.irq_pending = level;
	vm->comm[cpu]->state_commit = NVMM_AARCH64_STATE_INTR;
}

static void
inject_undef(struct vm *vm, int cpu)
{
	/* As libnvmm's nvmm_vcpu_inject(): the next run delivers it. */
	memset(&vm->comm[cpu]->event, 0, sizeof(vm->comm[cpu]->event));
	vm->comm[cpu]->event.type = NVMM_VCPU_EVENT_EXCP;
	vm->comm[cpu]->event.u.excp.esr = 0x2000000;	/* EC 0, IL */
	vm->comm[cpu]->event_commit = true;
}

static void
test_sysregs(struct vm *vm)
{
	struct nvmm_vcpu_exit exit;
	struct nvmm_aarch64_state *st;
	uint64_t esr;

	/* PSCI: hvc #0 with the function id in x0. */
	setup_op(vm, 0, OP_PSCI, 0, 0, 0, 0);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_HVC && exit.u.hvc.imm == 0 &&
	    getstate(vm, 0, NVMM_AARCH64_STATE_GPRS)->gprs[0] ==
	    PSCI_SYSTEM_OFF, "psci exit %#lx imm %#x", exit.reason,
	    exit.u.hvc.imm);

	/* PMCR_EL0 traps to userland (MDCR_EL2.TPMCR), which emulates it
	 * and steps; ACTLR_EL1 is RAZ/WI in the kernel. */
	setup_op(vm, 0, OP_SYSREG, 0, 0, 0, 0);
	run(vm, 0, &exit);
	esr = exit.u.sysreg.esr;
	CHECK(exit.reason == NVMM_VCPU_EXIT_SYSREG &&
	    SR_KEY(esr) == SR_ENC(3, 3, 9, 12, 0) && (esr & 1) &&
	    ((esr >> 5) & 31) == 0, "pmcr exit %#lx esr %#lx", exit.reason,
	    esr);
	if (exit.reason == NVMM_VCPU_EXIT_SYSREG) {
		st = getstate(vm, 0, NVMM_AARCH64_STATE_GPRS);
		st->gprs[(esr >> 5) & 31] = PMCR_FAKE;
		st->pc += 4;
		vm->comm[0]->state_commit = NVMM_AARCH64_STATE_GPRS;
		run(vm, 0, &exit);
		st = getstate(vm, 0, NVMM_AARCH64_STATE_GPRS);
		CHECK(exit.reason == NVMM_VCPU_EXIT_HVC &&
		    exit.u.hvc.imm == OP_SYSREG && st->gprs[0] == PMCR_FAKE &&
		    st->gprs[1] == 0, "after pmcr: exit %#lx x0 %#lx x1 %#lx",
		    exit.reason, st->gprs[0], st->gprs[1]);
	}

	/* An IMPDEF register (HCR_EL2.TIDCP): userland injects UNDEF and
	 * the guest lands on its vector with the syndrome. */
	setup_op(vm, 0, OP_IMPDEF, 0, 0, 0, 0);
	run(vm, 0, &exit);
	CHECK(exit.reason == NVMM_VCPU_EXIT_SYSREG, "impdef exit %#lx",
	    exit.reason);
	if (exit.reason == NVMM_VCPU_EXIT_SYSREG) {
		uint64_t pc = exit.exitstate.pc;

		inject_undef(vm, 0);
		run(vm, 0, &exit);
		st = getstate(vm, 0, NVMM_AARCH64_STATE_SYSREGS);
		CHECK(exit.reason == NVMM_VCPU_EXIT_HVC &&
		    exit.u.hvc.imm == HVC_VECTOR &&
		    exit.exitstate.pc == G_VEC + 0x204 &&
		    st->sysregs[NVMM_AARCH64_SYS_ESR] == 0x2000000 &&
		    st->sysregs[NVMM_AARCH64_SYS_ELR_EL1] == pc &&
		    (st->sysregs[NVMM_AARCH64_SYS_SPSR_EL1] & 0x3ff) == 0x3c5,
		    "undef: exit %#lx imm %#x pc %#lx esr %#lx elr %#lx "
		    "spsr %#lx", exit.reason, exit.u.hvc.imm,
		    exit.exitstate.pc, st->sysregs[NVMM_AARCH64_SYS_ESR],
		    st->sysregs[NVMM_AARCH64_SYS_ELR_EL1],
		    st->sysregs[NVMM_AARCH64_SYS_SPSR_EL1]);
	}
}

/* Set/way cleaning, emulated by cleaning all guest RAM: the data the
 * guest wrote through its cache must be in memory once the MMU is off. */
static void
test_setway(struct vm *vm, int iter)
{
	size_t len = vm->ramsz - G_TEST < (8 << 20) ? vm->ramsz - G_TEST :
	    (8 << 20);
	uint64_t r, bad = 0;
	double t;
	int i;

	t = now();
	for (i = 0; i < iter; i++) {
		r = do_op(vm, 0, OP_SETWAY, G_TEST, G_TEST + len,
		    0x1357000000000000UL + i, 0);
		if (r != 0)
			bad++;
		if (r != 0 && bad < 4)
			printf("  set/way pass %d: %lu stale lines\n", i, r);
	}
	t = now() - t;
	CHECK(bad == 0, "%lu of %d set/way passes saw stale data", bad, iter);
	printf("  %d set/way passes over %zu MB written, %zu MB guest RAM: "
	    "%.1f ms each\n", iter, len >> 20, vm->ramsz >> 20,
	    t * 1e3 / iter);
}

static void
sleep_until(double t)
{
	struct timespec ts;
	double d = t - now();

	if (d > 0.0015) {
		d -= 0.001;
		ts.tv_sec = (time_t)d;
		ts.tv_nsec = (long)((d - ts.tv_sec) * 1e9);
		nanosleep(&ts, NULL);
	}
	while (now() < t)
		;
}

/*
 * The guest's vtimer at hz for secs: VTIMER exits raise the IRQ line
 * (INTR state), the guest's handler moves CVAL on and asks for the line to
 * go down (hvc #0x21), WFI exits sleep until CVAL.  CVAL steps by whole
 * periods, so after n ticks the guest has run n periods: elapsed time
 * shows any drift between the guest's count and the host's clock.
 */
static void
test_timer(struct vm *vm, double secs, int hz, int spin)
{
	struct nvmm_vcpu_exit exit;
	struct nvmm_aarch64_state *st;
	uint64_t period, nticks = secs * hz, cval;
	uint64_t nvt = 0, nhalt = 0, nack = 0, nloop = 0;
	double t0, t, want, late;

	if (cap.arch.cntfrq == 0) {
		CHECK(0, "no cntfrq in the capability");
		return;
	}
	period = cap.arch.cntfrq / hz;
	setup_op(vm, 0, OP_TIMER, period, nticks, spin, 0);
	getstate(vm, 0, NVMM_AARCH64_STATE_SYSREGS)->sysregs[
	    NVMM_AARCH64_SYS_VBAR] = G_VEC2;
	vm->comm[0]->state_commit |= NVMM_AARCH64_STATE_SYSREGS;
	t0 = now();
	for (;;) {
		run(vm, 0, &exit);
		if (getenv("S2DEBUG") && (++nloop % 2000) == 0)
			printf("  [runs %lu: exit %#lx pc %#lx ctl %#lx masked %u "
			    "vtimer %lu ack %lu halt %lu]\n", vm->nruns,
			    exit.reason, exit.exitstate.pc, exit.exitstate.cntv_ctl,
			    (u_int)exit.exitstate.vtimer_masked, nvt, nack, nhalt);
		if (exit.reason == NVMM_VCPU_EXIT_VTIMER) {
			nvt++;
			set_irq(vm, 0, 1);
		} else if (exit.reason == NVMM_VCPU_EXIT_HVC &&
		    exit.u.hvc.imm == HVC_TICK) {
			/*
			 * The line follows the timer's level while it is
			 * masked: a handler that falls behind leaves CVAL in
			 * the past, and the kernel keeps the PPI masked.
			 */
			nack++;
			set_irq(vm, 0, exit.exitstate.vtimer_masked &&
			    (exit.exitstate.cntv_ctl & 7) == 5);
		} else if (exit.reason == NVMM_VCPU_EXIT_HALTED) {
			nhalt++;
			st = getstate(vm, 0, NVMM_AARCH64_STATE_TIMER);
			cval = st->timer.cval;
			if ((st->timer.ctl & 3) == 1 &&
			    !exit.exitstate.vtimer_masked &&
			    cval > exit.exitstate.cntvct)
				sleep_until(now() + (double)(cval -
				    exit.exitstate.cntvct) / cap.arch.cntfrq);
		} else if (exit.reason == NVMM_VCPU_EXIT_HVC &&
		    exit.u.hvc.imm == OP_TIMER) {
			break;
		} else {
			printf("  timer: exit %#lx imm %#x pc %#lx\n",
			    exit.reason, exit.u.hvc.imm, exit.exitstate.pc);
			if (exit.reason == NVMM_VCPU_EXIT_HVC &&
			    exit.u.hvc.imm == HVC_VECTOR)
				dump_vector(vm, 0);
			return;
		}
	}
	t = now() - t0;
	st = getstate(vm, 0, NVMM_AARCH64_STATE_GPRS);
	want = (double)nticks * period / cap.arch.cntfrq;
	late = (double)st->gprs[8] / cap.arch.cntfrq;
	printf("  %s %d Hz: %lu ticks in %.4f s (want %.4f, %+.2f ms), "
	    "latest %.3f ms; %lu vtimer, %lu ack, %lu halt exits\n",
	    spin ? "spin" : "wfi", hz, st->gprs[0], t, want, (t - want) * 1e3,
	    late * 1e3, nvt, nack, nhalt);
	CHECK(st->gprs[0] == nticks && nack == nticks &&
	    nvt >= 1 && nvt <= nticks,
	    "ticks %lu vtimer %lu ack %lu want %lu", st->gprs[0], nvt, nack,
	    nticks);
	CHECK(fabs(t - want) < 0.05 + 2.0 / hz, "drift %.2f ms",
	    (t - want) * 1e3);
}

int
main(int argc, char **argv)
{
	struct nvmm_ioc_capability c;
	struct vm vm;
	size_t mb = 256;
	double secs = 60;
	size_t hogmb = 0;
	int ch, iter = 1000, i, only3 = 0;

	while ((ch = getopt(argc, argv, "3H:m:n:T:")) != -1) {
		switch (ch) {
		case '3': only3 = 1; break;
		case 'H': hogmb = strtoul(optarg, NULL, 0); break;
		case 'm': mb = strtoul(optarg, NULL, 0); break;
		case 'n': iter = atoi(optarg); break;
		case 'T': secs = atof(optarg); break;
		default:
			fprintf(stderr, "usage: s2test [-3] [-H HOGMB] [-m MB] "
			    "[-n ITER] [-T TIMERSECS]\n");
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
	    "ipa %u nlr %u cntfrq %lu\n", cap.version, cap.state_size,
	    cap.comm_size, cap.max_machines, cap.max_vcpus, cap.max_ram,
	    cap.arch.ipa_bits, cap.arch.gic_nlr, cap.arch.cntfrq);

	vm_create(&vm, mb << 20, 2);
	printf("machine %u, %zu MB\n", vm.machid, mb);
	if (hogmb) {
		printf("pressure:\n");
		test_pressure(&vm, hogmb, 3);
		vm_destroy(&vm);
		goto done;
	}
	if (only3)
		goto p3;
	printf("ram:\n");	test_ram(&vm);
	printf("exits:\n");	test_exits(&vm);
	printf("remap:\n");	test_remap(&vm);
	printf("vcpus:\n");	test_vcpus(&vm, iter);
	printf("machines:\n");	test_machines(&vm, iter / 10 + 1);
	printf("fork:\n");	test_fork(&vm);
	printf("latency:\n");	test_latency(&vm, iter * 10);
p3:
	printf("sysregs:\n");	test_sysregs(&vm);
	printf("setway:\n");	test_setway(&vm, 5);
	printf("timer:\n");
	test_timer(&vm, secs / 20 < 0.5 ? secs : secs / 20, 1000, 1);
	test_timer(&vm, secs, 1000, 0);
	vm_destroy(&vm);
	if (only3)
		goto done;

	/* Machine churn: VMIDs come back clean. */
	for (i = 0; i < 20; i++) {
		vm_create(&vm, 16 << 20, 1);
		host_fill(&vm, i, 4096);
		if (do_op(&vm, 0, OP_CHECK, G_TEST, vm.ramsz, i, 4096) != 0)
			nfail++;
		vm_destroy(&vm);
	}
	npass++;
done:
	printf("s2test: %d passed, %d failed: %s\n", npass, nfail,
	    nfail ? "FAIL" : "PASS");
	return nfail != 0;
}
