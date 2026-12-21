// cx_tcc_arena.c — libtcc's private arena for the in-memory build
// (https://github.com/cx-home/cx-core-code/issues/398, DESIGN-398).
//
// Measured on box-2 (design-core398a, 12-08): one in-memory unit build asks
// libtcc's heap for 2.4-2.7 MB and gives it back, but the pages stay resident
// in the malloc magazine of the thread that built it, and cx builds its units
// on different worker threads, so several magazines each kept a copy (+4.3 MB
// after six units); and every TCCState was kept for the process (53-69 KB
// each) though only its relocated code block is needed.
//
// So, on macOS: one realloc hook (tcc_set_realloc) for the process. While a
// build is in flight (cx_ta_begin .. cx_ta_end, all of it under
// native_tcc_mem's lock) it serves libtcc from a region mapped for that
// build: bump allocation, the newest block grows in place and its free gives
// its room back, a 16-byte size word before each block; a request that does
// not fit falls to libc and is told apart by address. Requests made during
// tcc_relocate that are a whole number of 16 KB pages get their own mapping:
// the code block is one of them (cx_ta_keep finds the one holding cxn_main).
// The state is then deleted — the hook ignores that block's free — and the
// protections tcc_relocate gave its pages (text read+execute, data
// read+write) are put back, since tcc_delete leaves all of them read+write;
// the region is unmapped. What a build leaves is its code block (48-64 KB).
//
// Elsewhere (no mach_vm_region to read the protections back) the hook is not
// installed and native_tcc_mem keeps each state, as before.
#ifndef CX_TCC_ARENA_C
#define CX_TCC_ARENA_C /* included once: the cli build reaches it from more than one place */
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <libkern/OSCacheControl.h>

#define CX_TA_SIZE (64L << 20)   /* the region: address space, touched as used */
/* the page: read at run time (16 KB on Apple silicon, 4 KB on Intel macOS: tcc_relocate rounds its
   code block to it) */
#define CX_TA_PAGE ((long)getpagesize())
#define CX_TA_MAPS 8
#define CX_TA_PROTS 16

typedef void *cx_ta_realloc_fn(void *ptr, unsigned long size);
void tcc_set_realloc(cx_ta_realloc_fn *my_realloc);

typedef struct { char *p; long len; } cx_ta_map_t;
typedef struct { long off; long len; int prot; } cx_ta_prot_t;

static int cx_ta_installed;
static char *cx_ta_base;        /* the region; NULL: no build in flight (libc) */
static long cx_ta_top;
static char *cx_ta_last;        /* the newest block: it grows in place */
static long cx_ta_hi;           /* the region's peak use, this build */
static int cx_ta_relocating;
static cx_ta_map_t cx_ta_maps[CX_TA_MAPS];
static int cx_ta_nmaps;
static char *cx_ta_kept;        /* the code block: its free is ignored */
static long cx_ta_keptlen;
static cx_ta_prot_t cx_ta_prots[CX_TA_PROTS];
static int cx_ta_nprots;

static int cx_ta_in(void *p) {
	return cx_ta_base && (char *)p >= cx_ta_base && (char *)p < cx_ta_base + CX_TA_SIZE;
}

static int cx_ta_mapi(void *p) {
	for (int i = 0; i < cx_ta_nmaps; i++) {
		if (cx_ta_maps[i].p == (char *)p) return i;
	}
	return -1;
}

static void cx_ta_unmapi(int i) {
	munmap(cx_ta_maps[i].p, (size_t)cx_ta_maps[i].len);
	cx_ta_maps[i] = cx_ta_maps[--cx_ta_nmaps];
}

static void *cx_ta_realloc(void *p, unsigned long n) {
	if (p && cx_ta_kept && (char *)p == cx_ta_kept) {
		/* the code block outlives the state: tcc_delete's free of it is not one */
		return NULL;
	}
	if (!cx_ta_base) {
		if (n == 0) { free(p); return NULL; }
		return realloc(p, n);
	}
	int mi = p ? cx_ta_mapi(p) : -1;
	if (n == 0) {
		if (!p) return NULL;
		if (mi >= 0) { cx_ta_unmapi(mi); return NULL; }
		if (cx_ta_in(p)) {
			if ((char *)p == cx_ta_last) {
				cx_ta_top = (cx_ta_last - 16) - cx_ta_base;
				cx_ta_last = NULL;
			}
			return NULL;
		}
		free(p);
		return NULL;
	}
	if (!p && cx_ta_relocating && n >= (unsigned long)CX_TA_PAGE
	    && (n & (unsigned long)(CX_TA_PAGE - 1)) == 0 && cx_ta_nmaps < CX_TA_MAPS) {
		void *q = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
		if (q != MAP_FAILED) {
			cx_ta_maps[cx_ta_nmaps].p = (char *)q;
			cx_ta_maps[cx_ta_nmaps].len = (long)n;
			cx_ta_nmaps++;
			return q;
		}
	}
	if (mi >= 0) {
		long old = cx_ta_maps[mi].len;
		void *q = cx_ta_realloc(NULL, n);
		if (!q) return NULL;
		memcpy(q, p, (size_t)(old < (long)n ? old : (long)n));
		cx_ta_unmapi(cx_ta_mapi(p));
		return q;
	}
	if (p && !cx_ta_in(p)) return realloc(p, n);
	long m = (long)((n + 15) & ~15UL);
	long old = p ? *(long *)((char *)p - 16) : 0;
	if (p && (char *)p == cx_ta_last && ((char *)p - cx_ta_base) + m <= CX_TA_SIZE) {
		cx_ta_top = ((char *)p - cx_ta_base) + m;
		*(long *)((char *)p - 16) = m;
		if (cx_ta_top > cx_ta_hi) cx_ta_hi = cx_ta_top;
		return p;
	}
	if (p && m <= old) return p;
	if (cx_ta_top + 16 + m > CX_TA_SIZE) {
		void *q = malloc(n);
		if (q && p) memcpy(q, p, (size_t)(old < (long)n ? old : (long)n));
		return q;
	}
	char *q = cx_ta_base + cx_ta_top + 16;
	*(long *)(q - 16) = m;
	cx_ta_top += 16 + m;
	if (cx_ta_top > cx_ta_hi) cx_ta_hi = cx_ta_top;
	cx_ta_last = q;
	if (p) memcpy(q, p, (size_t)old);
	return q;
}

/* cx_ta_begin: a build starts; 1 = its libtcc requests come from a fresh region */
static int cx_ta_begin(void) {
	if (!cx_ta_installed) {
		tcc_set_realloc(cx_ta_realloc);
		cx_ta_installed = 1;
	}
	void *a = mmap(0, (size_t)CX_TA_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	if (a == MAP_FAILED) return 0;
	cx_ta_base = (char *)a;
	cx_ta_top = 0;
	cx_ta_hi = 0;
	cx_ta_last = NULL;
	cx_ta_relocating = 0;
	cx_ta_nmaps = 0;
	cx_ta_kept = NULL;
	cx_ta_keptlen = 0;
	cx_ta_nprots = 0;
	return 1;
}

static void cx_ta_relocate(int on) { cx_ta_relocating = on; }

/* cx_ta_keep: the mapping that holds F becomes the kept code block, its
   protections read; 0 when no mapping holds it (the unit is refused) */
static int cx_ta_keep(void *f) {
	for (int i = 0; i < cx_ta_nmaps; i++) {
		char *p = cx_ta_maps[i].p;
		long len = cx_ta_maps[i].len;
		if ((char *)f < p || (char *)f >= p + len) continue;
		cx_ta_nprots = 0;
		mach_vm_address_t a = (mach_vm_address_t)p;
		while (a < (mach_vm_address_t)(p + len)) {
			mach_vm_address_t q = a;
			mach_vm_size_t sz = 0;
			vm_region_basic_info_data_64_t info;
			mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
			mach_port_t obj;
			if (mach_vm_region(mach_task_self(), &q, &sz, VM_REGION_BASIC_INFO_64,
			                   (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) return 0;
			if (q > a) return 0; /* a hole inside the block: not one we can restore */
			mach_vm_address_t e = q + sz;
			if (e > (mach_vm_address_t)(p + len)) e = (mach_vm_address_t)(p + len);
			if (cx_ta_nprots == CX_TA_PROTS) return 0;
			cx_ta_prots[cx_ta_nprots].off = (long)(a - (mach_vm_address_t)p);
			cx_ta_prots[cx_ta_nprots].len = (long)(e - a);
			cx_ta_prots[cx_ta_nprots].prot = info.protection;
			cx_ta_nprots++;
			a = e;
		}
		cx_ta_kept = p;
		cx_ta_keptlen = len;
		return 1;
	}
	return 0;
}

/* cx_ta_end: after tcc_delete — the kept block's protections back, the region
   and any mapping libtcc did not free unmapped; answers the kept block's
   length (0 = none), its address in *kept */
static long cx_ta_end(void **kept) {
	long len = 0;
	*kept = NULL;
	if (cx_ta_kept) {
		for (int i = 0; i < cx_ta_nprots; i++) {
			mprotect(cx_ta_kept + cx_ta_prots[i].off, (size_t)cx_ta_prots[i].len, cx_ta_prots[i].prot);
		}
		sys_icache_invalidate(cx_ta_kept, (size_t)cx_ta_keptlen);
		int ki = cx_ta_mapi(cx_ta_kept);
		if (ki >= 0) cx_ta_maps[ki] = cx_ta_maps[--cx_ta_nmaps];
		*kept = cx_ta_kept;
		len = cx_ta_keptlen;
	}
	while (cx_ta_nmaps > 0) cx_ta_unmapi(0);
	if (cx_ta_base) munmap(cx_ta_base, (size_t)CX_TA_SIZE);
	cx_ta_base = NULL;
	cx_ta_kept = NULL;
	cx_ta_keptlen = 0;
	cx_ta_relocating = 0;
	return len;
}

static int cx_ta_on(void) { return 1; }
static long cx_ta_peak(void) { return cx_ta_hi; }

/* the process's physical footprint (what Activity Monitor and the tests read) */
static int64_t cx_ta_footprint(void) {
	task_vm_info_data_t i;
	mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
	if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i, &c) != KERN_SUCCESS) return 0;
	return (int64_t)i.phys_footprint;
}
#else
static int cx_ta_begin(void) { return 0; }
static void cx_ta_relocate(int on) { (void)on; }
static int cx_ta_keep(void *f) { (void)f; return 0; }
static long cx_ta_end(void **kept) { *kept = NULL; return 0; }
static int cx_ta_on(void) { return 0; }
static long cx_ta_peak(void) { return 0; }
static int64_t cx_ta_footprint(void) { return 0; }
#endif
#endif /* CX_TCC_ARENA_C */
