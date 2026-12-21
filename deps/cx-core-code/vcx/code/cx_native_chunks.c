// cx_native_chunks.c — each thread keeps up to two of the native arena's
// standard 64 KB chunks between native calls (cx-examples#301 #302: a small
// def called per statement — sql-roundtrips' key-of — took its call's first
// chunk from malloc and gave it back to free on every call; on macOS that
// size is a large-chunk allocation, about 100 ns of the 260 ns a native call
// cost over the compiled tree). The cache lives behind a pthread key, whose
// destructor frees what a thread kept when it exits.
//
// cxn_chunk_map / cxn_chunk_unmap (cx-private#1934, lever 9): a standard
// chunk's pages come from the system and go back to it at the arena's end,
// not from malloc and free — a freed 64 KB malloc block stays resident in
// its zone, so a dropped phase's memory (binary-trees' stretch tree, 6 MB)
// stayed under the next phase's peak. A big chunk (over the standard size)
// is mapped the same way, its mapped size in a 16-byte header at its start,
// and unmapped at its free: six freed 1 MB malloc blocks stayed resident on
// macOS too (libmalloc's large cache, 5.5 -> 11.8 MB in the test's second
// case).
// cxn_chunks_flush (https://github.com/cx-home/cx-private/issues/2119 P1,
// 'parked, it holds nothing'): a kept [par] thread gives what its cache holds
// back to the system before it parks — the cache is unmapped only at the
// thread's exit, so 18 parked threads held 1-2 chunks each (1.2 MB of a
// 2,000-row mandelbrot run's 8.8 MB peak, 2.3 MB at 16,000) under the
// caller's concat. Mode 1 unmaps the chunks (the cache is empty after); mode
// 2 keeps them mapped and gives their pages back (macOS:
// madvise(MADV_FREE_REUSABLE), taken again with MADV_FREE_REUSE at the next
// cxn_chunk_take; elsewhere MADV_DONTNEED) — no map call at the thread's next
// job. It answers the chunks given back.
// cxn_resident_bytes: the process's resident set now (the test of it).
// cxn_phys_bytes: the box's physical memory in bytes (0 where the system does
// not say) — a quarter of it is a native call's arena cap (native_arena_cap_bytes).
#include <stdlib.h>
#include <stdint.h>
#include <stdio.h>
#define CXN_CHUNK 65536 /* = native_chunk */
#if defined(_WIN32)
static void* cxn_chunk_map(size_t n) { return malloc(n); }
static void cxn_chunk_unmap(void* p, size_t n) { (void)n; free(p); }
static int64_t cxn_resident_bytes(void) { return 0; }
static int64_t cxn_phys_bytes(void) { return 0; }
static void* cxn_chunk_take(void) { return 0; }
static int cxn_chunk_give(void* p) { (void)p; return 0; }
static int64_t cxn_page_bytes(void) { return 0; }
static void cxn_chunk_decommit(void* p, size_t n) { (void)p; (void)n; }
static int cxn_chunks_flush(int mode) { (void)mode; return 0; }
#else
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif
static void* cxn_chunk_map(size_t n) {
	void* p = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	return p == MAP_FAILED ? 0 : p;
}
static void cxn_chunk_unmap(void* p, size_t n) { munmap(p, n); }
// cxn_chunk_decommit (https://github.com/cx-home/cx-private/issues/2121, S2b):
// gives the pages of [p, p+n) — page-aligned, inside a mapped chunk the
// caller holds — back to the system now and leaves the range mapped, read as
// zeroes: a fresh anonymous mapping laid over it in place (MAP_FIXED). The
// chunk's own unmap at the arena's end then unmaps the range as before, and no
// other mapping can take the hole meanwhile (munmap would leave one). macOS's
// madvise(MADV_DONTNEED / MADV_FREE) keeps the pages resident until pressure,
// so the peak would not move.
static void cxn_chunk_decommit(void* p, size_t n) { (void)mmap(p, n, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); }
static int64_t cxn_page_bytes(void) { return (int64_t)sysconf(_SC_PAGESIZE); }
#if defined(__APPLE__)
#include <mach/mach.h>
#include <sys/sysctl.h>
static int64_t cxn_resident_bytes(void) {
	struct mach_task_basic_info info;
	mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
	if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) != KERN_SUCCESS) return 0;
	return (int64_t)info.resident_size;
}
static int64_t cxn_phys_bytes(void) {
	int64_t m = 0; size_t n = sizeof(m);
	if (sysctlbyname("hw.memsize", &m, &n, 0, 0) != 0) return 0;
	return m;
}
#else
static int64_t cxn_resident_bytes(void) {
	long a = 0, b = 0;
	FILE* f = fopen("/proc/self/statm", "r");
	if (!f) return 0;
	if (fscanf(f, "%ld %ld", &a, &b) != 2) b = 0;
	fclose(f);
	return (int64_t)b * (int64_t)sysconf(_SC_PAGESIZE);
}
static int64_t cxn_phys_bytes(void) {
	long p = sysconf(_SC_PHYS_PAGES), z = sysconf(_SC_PAGESIZE);
	if (p <= 0 || z <= 0) return 0;
	return (int64_t)p * (int64_t)z;
}
#endif
#define CXN_CHUNK_KEEP 8
// cold: the cache's first COLD chunks had their pages given back and are
// still mapped (cxn_chunks_flush mode 2)
typedef struct { int n; int cold; void* p[CXN_CHUNK_KEEP]; } cxn_chunk_cache;
static pthread_key_t cxn_chunks_key;
static pthread_once_t cxn_chunks_once = PTHREAD_ONCE_INIT;
static void cxn_chunks_drop(void* c) {
	cxn_chunk_cache* k = (cxn_chunk_cache*)c;
	while (k->n > 0) cxn_chunk_unmap(k->p[--k->n], CXN_CHUNK);
	free(k);
}
static void cxn_chunks_init(void) { pthread_key_create(&cxn_chunks_key, cxn_chunks_drop); }
static void* cxn_chunk_take(void) {
	pthread_once(&cxn_chunks_once, cxn_chunks_init);
	cxn_chunk_cache* k = (cxn_chunk_cache*)pthread_getspecific(cxn_chunks_key);
	if (!k || k->n <= 0) return 0;
	void* p = k->p[--k->n];
	if (k->n < k->cold) {
		k->cold = k->n;
#if defined(MADV_FREE_REUSE)
		madvise(p, CXN_CHUNK, MADV_FREE_REUSE);
#endif
	}
	return p;
}
static int cxn_chunks_flush(int mode) {
	pthread_once(&cxn_chunks_once, cxn_chunks_init);
	cxn_chunk_cache* k = (cxn_chunk_cache*)pthread_getspecific(cxn_chunks_key);
	if (!k) return 0;
	int gone = 0;
	if (mode == 2) {
		for (int i = k->cold; i < k->n; i++, gone++) {
#if defined(MADV_FREE_REUSABLE)
			madvise(k->p[i], CXN_CHUNK, MADV_FREE_REUSABLE);
#else
			madvise(k->p[i], CXN_CHUNK, MADV_DONTNEED);
#endif
		}
		k->cold = k->n;
		return gone;
	}
	while (k->n > 0) { cxn_chunk_unmap(k->p[--k->n], CXN_CHUNK); gone++; }
	k->cold = 0;
	return gone;
}
static int cxn_chunk_give(void* p) {
	pthread_once(&cxn_chunks_once, cxn_chunks_init);
	cxn_chunk_cache* k = (cxn_chunk_cache*)pthread_getspecific(cxn_chunks_key);
	if (!k) {
		k = (cxn_chunk_cache*)calloc(1, sizeof(cxn_chunk_cache));
		if (!k || pthread_setspecific(cxn_chunks_key, k) != 0) { free(k); return 0; }
	}
	if (k->n >= CXN_CHUNK_KEEP) return 0;
	k->p[k->n++] = p;
	return 1;
}
#endif
