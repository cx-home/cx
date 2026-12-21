// strings_trace.c — https://github.com/cx-home/cx-examples/issues/249: the string literals of the cli's
// __TEXT,__cstring a run READS, first read first (`make cli-strings` writes vcx/cli.strings.c from them, and the
// cli's link lays those literals out together: CLI_LAYOUT_CFLAGS).
//
// A dylib for DYLD_INSERT_LIBRARIES, active when CX_STRINGS_OUT names a file. At load it copies the whole pages of
// the main image's __cstring and takes every access from the pages themselves. A read of a literal faults; the
// handler notes the address and moves the faulting load's base register (bits 9:5 of the arm64 instruction, else
// one other x register that points into the section — a load that faults again finds the next) to the copy, so the
// read goes on there and the section stays closed: each literal read through its own address is one noted address.
// A load with no such register opens its page until the next fault. Train on a cli linked WITHOUT the list (make
// cli-strings builds one): on a cli whose read literals already lie together the trace read short (226 of 873
// literals for `cx --version`, box-2 arm64; the cause was not established). At exit each noted literal is written once to
// $CX_STRINGS_OUT as a line X("…") — every byte outside [A-Za-z0-9 _.,:;=()/+*-] as a three-digit octal escape.
// arm64 Mach-O only; no part of any build.
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__APPLE__) && defined(__aarch64__)
#define CAP (1u << 22)
static uintptr_t lo, hi, wopen;
static uint8_t *sec;
static unsigned long sec_len;
static size_t pg;
static intptr_t delta;
static _Atomic unsigned n;
static _Atomic int lk;
static uint32_t *fa;

static void on_fault(int sig, siginfo_t *si, void *u) {
	uintptr_t a = (uintptr_t)si->si_addr;
	if (a < lo || a >= hi) {
		signal(sig, SIG_DFL);
		return;
	}
	ucontext_t *uc = (ucontext_t *)u;
	uintptr_t pc = (uintptr_t)uc->uc_mcontext->__ss.__pc;
	unsigned k = atomic_fetch_add(&n, 1);
	if (k < CAP) fa[k] = (uint32_t)(a - (uintptr_t)sec);
	int moved = 0;
	unsigned rn = (*(uint32_t *)pc >> 5) & 31;
	if (rn < 29) {
		uintptr_t v = (uintptr_t)uc->uc_mcontext->__ss.__x[rn];
		if (v >= lo && v < hi) {
			uc->uc_mcontext->__ss.__x[rn] = v + delta;
			moved = 1;
		}
	}
	for (int r = 0; !moved && r < 29; r++) {
		uintptr_t v = (uintptr_t)uc->uc_mcontext->__ss.__x[r];
		if (v >= lo && v < hi) {
			uc->uc_mcontext->__ss.__x[r] = v + delta;
			moved = 1;
		}
	}
	uintptr_t p = a & ~(pg - 1);
	while (atomic_exchange(&lk, 1)) {
	}
	if (wopen && (moved || wopen != p)) {
		mprotect((void *)wopen, pg, PROT_NONE);
		wopen = 0;
	}
	if (!moved) {
		wopen = p;
		mprotect((void *)p, pg, PROT_READ);
	}
	atomic_store(&lk, 0);
}

__attribute__((constructor)) static void strings_trace_init(void) {
	if (!getenv("CX_STRINGS_OUT")) return;
	pg = (size_t)getpagesize();
	uint32_t ix = 0;
	for (uint32_t q = 0; q < _dyld_image_count(); q++)
		if (_dyld_get_image_header(q)->filetype == MH_EXECUTE) {
			ix = q;
			break;
		}
	sec = getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(ix), "__TEXT", "__cstring", &sec_len);
	if (!sec) return;
	uintptr_t l = ((uintptr_t)sec + pg - 1) & ~(pg - 1), h = ((uintptr_t)sec + sec_len) & ~(pg - 1);
	if (h <= l) return;
	void *copy = mmap(0, h - l, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	fa = mmap(0, (size_t)CAP * 4, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	if (copy == MAP_FAILED || fa == MAP_FAILED) return;
	memcpy(copy, (void *)l, h - l);
	mprotect(copy, h - l, PROT_READ);
	delta = (intptr_t)copy - (intptr_t)l;
	struct sigaction sa;
	memset(&sa, 0, sizeof sa);
	sa.sa_sigaction = on_fault;
	sa.sa_flags = SA_SIGINFO;
	sigfillset(&sa.sa_mask);
	sigaction(SIGBUS, &sa, 0);
	sigaction(SIGSEGV, &sa, 0);
	lo = l;
	hi = h;
	if (mprotect((void *)lo, hi - lo, PROT_NONE) != 0) {
		perror("strings_trace: mprotect");
		lo = hi = 0;
	}
}

__attribute__((destructor)) static void strings_trace_dump(void) {
	const char *out = getenv("CX_STRINGS_OUT");
	if (!out || !lo) return;
	uintptr_t l = lo, h = hi;
	lo = hi = 0;
	mprotect((void *)l, h - l, PROT_READ);
	unsigned m = atomic_load(&n);
	if (m > CAP) m = CAP;
	uint8_t *seen = calloc(sec_len / 8 + 1, 1);
	FILE *f = fopen(out, "w");
	if (!f || !seen) return;
	for (unsigned k = 0; k < m; k++) {
		unsigned long a = fa[k], s = a, e = a;
		if (a >= sec_len) continue;
		while (s > 0 && sec[s - 1] != 0) s--;
		while (e < sec_len && sec[e] != 0) e++;
		if (e == s || (seen[s >> 3] & (1u << (s & 7)))) continue;
		seen[s >> 3] |= (uint8_t)(1u << (s & 7));
		fputs("X(\"", f);
		for (unsigned long i = s; i < e; i++) {
			uint8_t c = sec[i];
			if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || (c && strchr(" _.,:;=()/+*-", c)))
				fputc(c, f);
			else
				fprintf(f, "\\%03o", c);
		}
		fputs("\")\n", f);
	}
	fclose(f);
}
#endif
