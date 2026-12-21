// data_trace.c — https://github.com/cx-home/cx-private/issues/2052: the addresses of a built program's __DATA
// (__data, __common, __bss) a run TOUCHES, first touch first (`make kit-strings` names the globals at them,
// vcx/kit.data.order, and `cx build` links those globals together: build_verb.v build_link_image).
//
// A dylib for DYLD_INSERT_LIBRARIES, active when CX_DATA_OUT names a file. At load it closes the whole pages of the
// three sections and takes the task's bad-access and breakpoint exceptions on a thread of its own: a touch of a
// closed page opens it for the ONE instruction that faulted (the thread's single-step bit), notes the address, and
// the step's exception closes the page again — every touch is one noted address, a read or a write, whatever
// the instruction. (A system call handed a closed page fails with EFAULT instead: train on programs that read no
// file into a global.) After 2,000,000 touches the pages stay open (a start is a few hundred thousand; a loop over a global is not the start). At exit each address noted is written once to
// $CX_DATA_OUT, 16 hex digits less the image's slide — what `nm -n` prints for the program — first touch first.
// arm64 Mach-O only; no part of any build.
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__APPLE__) && defined(__aarch64__)
#define MAXR 3
#define MAXT 64
#define CAP 2000000UL
static struct { uintptr_t lo, hi; } rg[MAXR];
static int nrg;
static intptr_t slide;
static uintptr_t glo, ghi, pg;
static uint8_t *seen;
static uint32_t *first;
static unsigned long nfirst, nev;
static volatile int allopen;
static struct { mach_port_t t; uintptr_t p; } op[MAXT];
static mach_port_t eport;

static int inside(uintptr_t a) {
	for (int i = 0; i < nrg; i++)
		if (a >= rg[i].lo && a < rg[i].hi) return 1;
	return 0;
}

static void step(thread_t t, int on) {
	arm_debug_state64_t ds;
	mach_msg_type_number_t n = ARM_DEBUG_STATE64_COUNT;
	if (thread_get_state(t, ARM_DEBUG_STATE64, (thread_state_t)&ds, &n) != KERN_SUCCESS) memset(&ds, 0, sizeof ds);
	if (on) ds.__mdscr_el1 |= 1;
	else ds.__mdscr_el1 &= ~1ULL;
	thread_set_state(t, ARM_DEBUG_STATE64, (thread_state_t)&ds, ARM_DEBUG_STATE64_COUNT);
}

static void open_all(void) {
	allopen = 1;
	for (int i = 0; i < nrg; i++) mprotect((void *)rg[i].lo, rg[i].hi - rg[i].lo, PROT_READ | PROT_WRITE);
}

#pragma pack(push, 4)
typedef struct {
	mach_msg_header_t h;
	mach_msg_body_t b;
	mach_msg_port_descriptor_t thread, task;
	NDR_record_t ndr;
	exception_type_t exc;
	mach_msg_type_number_t ncode;
	int64_t code[2];
	char trailer[64];
} Req;
typedef struct {
	mach_msg_header_t h;
	NDR_record_t ndr;
	kern_return_t ret;
} Rep;
#pragma pack(pop)

static void *server(void *x) {
	(void)x;
	for (;;) {
		Req r;
		memset(&r, 0, sizeof r);
		if (mach_msg(&r.h, MACH_RCV_MSG, 0, sizeof r, eport, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) != KERN_SUCCESS) continue;
		thread_t t = r.thread.name;
		kern_return_t ret = KERN_FAILURE;
		uintptr_t a = (uintptr_t)r.code[1];
		if (r.exc == EXC_BAD_ACCESS && inside(a)) {
			if (!allopen) {
				uintptr_t g = a - glo;
				if (!seen[g]) {
					seen[g] = 1;
					first[nfirst++] = (uint32_t)g;
				}
				if (++nev > CAP) open_all();
				else {
					int i = 0;
					while (i < MAXT - 1 && op[i].t && op[i].t != t) i++;
					op[i].t = t;
					op[i].p = a & ~(pg - 1);
					mprotect((void *)op[i].p, pg, PROT_READ | PROT_WRITE);
					step(t, 1);
				}
			}
			ret = KERN_SUCCESS;
		} else if (r.exc == EXC_BREAKPOINT) {
			for (int i = 0; i < MAXT; i++)
				if (op[i].t == t) {
					int other = 0;
					for (int j = 0; j < MAXT; j++)
						if (j != i && op[j].p == op[i].p) other = 1;
					if (op[i].p && !other && !allopen) mprotect((void *)op[i].p, pg, PROT_NONE);
					op[i].p = 0;
					step(t, 0);
					ret = KERN_SUCCESS;
				}
		}
		Rep rp;
		memset(&rp, 0, sizeof rp);
		rp.h.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(r.h.msgh_bits), 0);
		rp.h.msgh_remote_port = r.h.msgh_remote_port;
		rp.h.msgh_size = sizeof rp;
		rp.h.msgh_id = r.h.msgh_id + 100;
		rp.ndr = r.ndr;
		rp.ret = ret;
		mach_msg(&rp.h, MACH_SEND_MSG, sizeof rp, 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
		mach_port_deallocate(mach_task_self(), r.task.name);
		int held = 0;
		for (int i = 0; i < MAXT; i++)
			if (op[i].t == t) held = 1;
		if (!held) mach_port_deallocate(mach_task_self(), t);
	}
	return 0;
}

static void data_trace_dump(void) {
	const char *out = getenv("CX_DATA_OUT");
	if (!out || !nrg) return;
	open_all();
	FILE *f = fopen(out, "w");
	if (!f) return;
	for (unsigned long k = 0; k < nfirst; k++) fprintf(f, "%016lx\n", (unsigned long)(glo + first[k] - slide));
	fclose(f);
}

__attribute__((constructor)) static void data_trace_init(void) {
	if (!getenv("CX_DATA_OUT")) return;
	pg = (uintptr_t)getpagesize();
	const struct mach_header_64 *mh = 0;
	for (uint32_t q = 0; q < _dyld_image_count(); q++)
		if (_dyld_get_image_header(q)->filetype == MH_EXECUTE) {
			mh = (const struct mach_header_64 *)_dyld_get_image_header(q);
			slide = _dyld_get_image_vmaddr_slide(q);
			break;
		}
	if (!mh) return;
	static const char *names[MAXR] = { "__data", "__common", "__bss" };
	glo = ~(uintptr_t)0;
	uintptr_t prev_end = 0;
	for (int i = 0; i < MAXR; i++) {
		unsigned long sz = 0;
		uintptr_t d = (uintptr_t)getsectiondata(mh, "__DATA", names[i], &sz);
		if (!d) continue;
		uintptr_t lo = (d + pg - 1) & ~(pg - 1), hi = (d + sz) & ~(pg - 1);
		// a section that starts where the one before it ended (less its alignment) shares that page with it alone: closed too
		if (nrg && d >= prev_end && d - prev_end < 64 && hi > rg[nrg - 1].hi) {
			rg[nrg - 1].hi = hi;
			if (hi > ghi) ghi = hi;
			prev_end = d + sz;
			continue;
		}
		prev_end = d + sz;
		if (hi <= lo) continue;
		rg[nrg].lo = lo;
		rg[nrg].hi = hi;
		nrg++;
		if (lo < glo) glo = lo;
		if (hi > ghi) ghi = hi;
	}
	if (!nrg) return;
	seen = mmap(0, ghi - glo, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	first = mmap(0, (ghi - glo) * 4, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	if (seen == MAP_FAILED || first == MAP_FAILED) {
		nrg = 0;
		return;
	}
	if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &eport) != KERN_SUCCESS
		|| mach_port_insert_right(mach_task_self(), eport, eport, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS
		|| task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS | EXC_MASK_BREAKPOINT, eport, EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES, ARM_THREAD_STATE64) != KERN_SUCCESS) {
		nrg = 0;
		return;
	}
	pthread_t th;
	if (pthread_create(&th, 0, server, 0) != 0) {
		nrg = 0;
		return;
	}
	atexit(data_trace_dump);
	for (int i = 0; i < nrg; i++) mprotect((void *)rg[i].lo, rg[i].hi - rg[i].lo, PROT_NONE);
}
#endif
