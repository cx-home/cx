// cold_view_pool.h — cx-private#2037 P19X (CX_2037_MHOLD, design-private2037q
// 19:11): the scan views' block buffers (ColdImage.cached_view, each sized to
// min(2 MiB, its image's bytes rounded to blocks) and taken at the view's
// first read) held between walks and reused: walk_end gives a buffer back,
// the next view takes the smallest held buffer that fits it (and is at most
// twice its size). What is held is capped in BYTES, CX_VPOOL_BYTES; past that
// a buffer is freed as before.
#ifndef CX_COLD_VIEW_POOL_H
#define CX_COLD_VIEW_POOL_H
#include <stdlib.h>
#define CX_VPOOL_SLOTS 256
#define CX_VPOOL_BYTES ((size_t)8 << 20)
#ifndef _WIN32
#include <pthread.h>
static pthread_mutex_t cx_vpool_mu = PTHREAD_MUTEX_INITIALIZER;
static void *cx_vpool_p[CX_VPOOL_SLOTS];
static size_t cx_vpool_c[CX_VPOOL_SLOTS];
static int cx_vpool_n = 0;
static size_t cx_vpool_held_bytes = 0;
// a held buffer of at least n bytes (and at most 2 n), or NULL (the caller
// mallocs one); *cap = its size
static void *cx_vpool_take(size_t n, size_t *cap) {
	void *p = NULL;
	pthread_mutex_lock(&cx_vpool_mu);
	int best = -1;
	for (int i = 0; i < cx_vpool_n; i++) {
		size_t c = cx_vpool_c[i];
		if (c >= n && c <= 2 * n && (best < 0 || c < cx_vpool_c[best])) best = i;
	}
	if (best >= 0) {
		p = cx_vpool_p[best];
		*cap = cx_vpool_c[best];
		cx_vpool_held_bytes -= cx_vpool_c[best];
		cx_vpool_n--;
		cx_vpool_p[best] = cx_vpool_p[cx_vpool_n];
		cx_vpool_c[best] = cx_vpool_c[cx_vpool_n];
	}
	pthread_mutex_unlock(&cx_vpool_mu);
	return p;
}
// 1 = held for a next view; 0 = past the byte cap (the caller frees it)
static int cx_vpool_give(void *p, size_t c) {
	int kept = 0;
	pthread_mutex_lock(&cx_vpool_mu);
	if (cx_vpool_n < CX_VPOOL_SLOTS && cx_vpool_held_bytes + c <= CX_VPOOL_BYTES) {
		cx_vpool_p[cx_vpool_n] = p;
		cx_vpool_c[cx_vpool_n] = c;
		cx_vpool_n++;
		cx_vpool_held_bytes += c;
		kept = 1;
	}
	pthread_mutex_unlock(&cx_vpool_mu);
	return kept;
}
// the bytes the pool holds now
static long long cx_vpool_held_now(void) {
	pthread_mutex_lock(&cx_vpool_mu);
	long long n = (long long)cx_vpool_held_bytes;
	pthread_mutex_unlock(&cx_vpool_mu);
	return n;
}
#else
static long long cx_vpool_held_now(void) { return 0; }
static void *cx_vpool_take(size_t n, size_t *cap) { return NULL; }
static int cx_vpool_give(void *p, size_t c) { return 0; }
#endif
#endif
