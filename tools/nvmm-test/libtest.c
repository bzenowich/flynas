/*
 * libtest: libnvmm on aarch64 (P3).  A guest with its MMU on stores and
 * loads every size and sign-extension form to a fake device through
 * nvmm_assist_mem(); nvmm_gva_to_gpa() walks the guest's tables (block,
 * L3 page, read-only, XN, unmapped).
 *
 * Build: tools/nvmm-test/build.sh.  Run as root with nvmm loaded.
 */
#include <sys/types.h>
#include <sys/mman.h>
#include <err.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <nvmm.h>

#define	G_CODE		0x0000
#define	G_L1		0x1000
#define	G_L2		0x2000
#define	G_L3		0x3000
#define	G_VEC		0x4000
#define	G_PAGE		0x300000	/* what VA 2 GB maps (read-only, L3) */
#define	VA_WIN		0x80000000UL
#define	G_MMIO		0x40001000UL
#define	RAMSZ		(8 << 20)
#define	X3_VAL		0xfedcba9876543210UL

extern char lt_code[], lt_code_end[];
__asm__(
"	.text\n"
"	.balign 16\n"
"	.globl lt_code, lt_code_end\n"
"lt_code:\n"
"	mov	x2, #0x81\n"
"	strb	w2, [x1, #0]\n"
"	mov	x2, #0x8234\n"
"	strh	w2, [x1, #2]\n"
"	movz	x2, #0xcdef\n"
"	movk	x2, #0x89ab, lsl #16\n"
"	str	w2, [x1, #4]\n"
"	str	x3, [x1, #8]\n"
"	str	xzr, [x1, #16]\n"
"	ldrb	w4, [x1, #0]\n"
"	ldrsb	x5, [x1, #0]\n"
"	ldrsb	w6, [x1, #0]\n"
"	ldrh	w7, [x1, #2]\n"
"	ldrsh	x8, [x1, #2]\n"
"	ldr	w9, [x1, #4]\n"
"	ldrsw	x10, [x1, #4]\n"
"	ldr	x11, [x1, #8]\n"
"	ldr	x12, [x1, #16]\n"
"	ldrsh	w13, [x1, #2]\n"
"	hvc	#1\n"
"lt_code_end:\n"
);

static int nfail, npass;
static uint8_t dev[64];
static int nmem;

#define	CHECK(cond, ...) do {						\
	if (cond) { npass++; } else {					\
		nfail++; printf("FAIL %s:%d: ", __func__, __LINE__);	\
		printf(__VA_ARGS__); printf("\n");			\
	}								\
} while (0)

static void
mem_cb(struct nvmm_mem *mem)
{
	uint64_t off = mem->gpa - G_MMIO;

	nmem++;
	if (off + mem->size > sizeof(dev)) {
		printf("  mmio out of range: gpa %#lx\n", mem->gpa);
		return;
	}
	if (mem->write)
		memcpy(dev + off, mem->data, mem->size);
	else
		memcpy(mem->data, dev + off, mem->size);
}

static void
build(uint8_t *ram)
{
	uint64_t *l1 = (uint64_t *)(ram + G_L1);
	uint64_t *l2 = (uint64_t *)(ram + G_L2);
	uint64_t *l3 = (uint64_t *)(ram + G_L3);
	uint32_t *vec = (uint32_t *)(ram + G_VEC);
	const uint64_t af = 1UL << 10, ish = 3UL << 8;
	int i;

	l1[0] = 0x00000000UL | af | ish | 1;			/* RAM */
	l1[1] = 0x40000000UL | af | (1 << 2) | 1 | (3UL << 53); /* dev, XN */
	l1[2] = G_L2 | 3;
	l2[0] = G_L3 | 3;
	l3[0] = G_PAGE | af | ish | (1UL << 7) | 3;	/* read-only page */
	l3[1] = (G_PAGE + 0x1000) | af | ish | (1UL << 6) | 3;	/* EL0 */
	for (i = 0; i < 0x800 / 4; i++)
		vec[i] = 0xd4000002u | (0xee << 5);		/* hvc #0xee */
	memcpy(ram + G_CODE, lt_code, lt_code_end - lt_code);
}

int
main(void)
{
	struct nvmm_assist_callbacks cbs = { .io = NULL, .mem = mem_cb };
	struct nvmm_machine mach;
	struct nvmm_vcpu vcpu;
	struct nvmm_aarch64_state *st;
	struct nvmm_capability cap;
	gpaddr_t gpa;
	nvmm_prot_t prot;
	uint8_t *ram;
	int r;

	setvbuf(stdout, NULL, _IOLBF, 0);
	if (nvmm_init() == -1)
		err(1, "nvmm_init");
	if (nvmm_capability(&cap) == -1)
		err(1, "nvmm_capability");
	printf("libnvmm: nvmm v%u, cntfrq %lu\n", cap.version,
	    cap.arch.cntfrq);
	if (nvmm_machine_create(&mach) == -1)
		err(1, "machine_create");
	if (nvmm_vcpu_create(&mach, 0, &vcpu) == -1)
		err(1, "vcpu_create");
	if (nvmm_vcpu_configure(&mach, &vcpu, NVMM_VCPU_CONF_CALLBACKS,
	    &cbs) == -1)
		err(1, "vcpu_configure");
	ram = mmap(NULL, RAMSZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
	    -1, 0);
	if (ram == MAP_FAILED)
		err(1, "mmap");
	if (nvmm_hva_map(&mach, (uintptr_t)ram, RAMSZ) == -1)
		err(1, "hva_map");
	if (nvmm_gpa_map(&mach, (uintptr_t)ram, 0, RAMSZ,
	    PROT_READ | PROT_WRITE | PROT_EXEC) == -1)
		err(1, "gpa_map");
	build(ram);

	if (nvmm_vcpu_getstate(&mach, &vcpu, NVMM_AARCH64_STATE_ALL) == -1)
		err(1, "getstate");
	st = vcpu.state;
	/* MMU off: identity. */
	r = nvmm_gva_to_gpa(&mach, &vcpu, 0x123456, &gpa, &prot);
	CHECK(r == 0 && gpa == 0x123456 && prot == NVMM_PROT_ALL,
	    "mmu off: r %d gpa %#lx prot %#lx", r, gpa, prot);

	st->gprs[1] = G_MMIO;
	st->gprs[3] = X3_VAL;
	st->pc = G_CODE;
	st->pstate = 0x3c5;
	st->sysregs[NVMM_AARCH64_SYS_MAIR] = 0x04ff;
	st->sysregs[NVMM_AARCH64_SYS_TCR] = 25 | (1 << 8) | (1 << 10) |
	    (3 << 12) | (1UL << 23) | (2UL << 32);
	st->sysregs[NVMM_AARCH64_SYS_TTBR0] = G_L1;
	st->sysregs[NVMM_AARCH64_SYS_VBAR] = G_VEC;
	st->sysregs[NVMM_AARCH64_SYS_SCTLR] = 0x30d00800 | 1 | (1 << 2) |
	    (1 << 12);
	st->sysregs[NVMM_AARCH64_SYS_SP_EL1] = RAMSZ - 16;
	if (nvmm_vcpu_setstate(&mach, &vcpu, NVMM_AARCH64_STATE_GPRS |
	    NVMM_AARCH64_STATE_SYSREGS) == -1)
		err(1, "setstate");

	/* The walk, MMU on. */
	r = nvmm_gva_to_gpa(&mach, &vcpu, 0x5678, &gpa, &prot);
	CHECK(r == 0 && gpa == 0x5678 && prot == (NVMM_PROT_READ |
	    NVMM_PROT_WRITE | NVMM_PROT_EXEC), "block: r %d gpa %#lx prot "
	    "%#lx", r, gpa, prot);
	r = nvmm_gva_to_gpa(&mach, &vcpu, G_MMIO + 8, &gpa, &prot);
	CHECK(r == 0 && gpa == G_MMIO + 8 && prot == (NVMM_PROT_READ |
	    NVMM_PROT_WRITE), "device: r %d gpa %#lx prot %#lx", r, gpa, prot);
	r = nvmm_gva_to_gpa(&mach, &vcpu, VA_WIN + 0x10, &gpa, &prot);
	CHECK(r == 0 && gpa == G_PAGE + 0x10 && prot == (NVMM_PROT_READ |
	    NVMM_PROT_EXEC), "l3 ro: r %d gpa %#lx prot %#lx", r, gpa, prot);
	r = nvmm_gva_to_gpa(&mach, &vcpu, VA_WIN + 0x1ff8, &gpa, &prot);
	CHECK(r == 0 && gpa == G_PAGE + 0x1ff8 && (prot & NVMM_PROT_USER),
	    "l3 user: r %d gpa %#lx prot %#lx", r, gpa, prot);
	r = nvmm_gva_to_gpa(&mach, &vcpu, VA_WIN + 0x2000, &gpa, &prot);
	CHECK(r == -1 && errno == EFAULT, "unmapped l3: r %d", r);
	r = nvmm_gva_to_gpa(&mach, &vcpu, 0xc0000000UL, &gpa, &prot);
	CHECK(r == -1 && errno == EFAULT, "unmapped l1: r %d", r);
	r = nvmm_gva_to_gpa(&mach, &vcpu, 0xffff000000000000UL, &gpa, &prot);
	CHECK(r == -1 && errno == EFAULT, "ttbr1 (EPD1): r %d", r);

	/* MMIO through the assist. */
	for (;;) {
		if (nvmm_vcpu_run(&mach, &vcpu) == -1)
			err(1, "run");
		if (vcpu.exit->reason == NVMM_VCPU_EXIT_NONE)
			continue;
		if (vcpu.exit->reason == NVMM_VCPU_EXIT_MEMORY) {
			if (nvmm_assist_mem(&mach, &vcpu) == -1) {
				printf("  assist_mem: %s, esr %#lx\n",
				    strerror(errno), vcpu.exit->u.mem.esr);
				nfail++;
				break;
			}
			continue;
		}
		break;
	}
	CHECK(vcpu.exit->reason == NVMM_VCPU_EXIT_HVC &&
	    vcpu.exit->u.hvc.imm == 1, "exit %#lx imm %#x pc %#lx",
	    vcpu.exit->reason, vcpu.exit->u.hvc.imm, vcpu.exit->exitstate.pc);
	if (vcpu.exit->reason != NVMM_VCPU_EXIT_HVC)
		nvmm_vcpu_dump(&mach, &vcpu);
	CHECK(nmem == 15, "%d mmio callbacks, want 15", nmem);
	nvmm_vcpu_getstate(&mach, &vcpu, NVMM_AARCH64_STATE_GPRS);
#define	REG(n, v)	CHECK(st->gprs[n] == (uint64_t)(v),		\
	    "x%d = %#lx, want %#lx", n, st->gprs[n], (uint64_t)(v))
	REG(4, 0x81);
	REG(5, 0xffffffffffffff81UL);
	REG(6, 0xffffff81UL);
	REG(7, 0x8234);
	REG(8, 0xffffffffffff8234UL);
	REG(9, 0x89abcdefUL);
	REG(10, 0xffffffff89abcdefUL);
	REG(11, X3_VAL);
	REG(12, 0);
	REG(13, 0xffff8234UL);
	CHECK(dev[0] == 0x81 && dev[2] == 0x34 && dev[3] == 0x82 &&
	    dev[16] == 0, "device bytes %02x %02x %02x %02x", dev[0], dev[1],
	    dev[2], dev[3]);

	nvmm_vcpu_destroy(&mach, &vcpu);
	nvmm_machine_destroy(&mach);
	printf("libtest: %d passed, %d failed: %s\n", npass, nfail,
	    nfail ? "FAIL" : "PASS");
	return nfail != 0;
}
