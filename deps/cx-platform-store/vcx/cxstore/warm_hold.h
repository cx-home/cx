// warm_hold.h — cx-private#2037 P19X (CX_2037_MHOLD): the warm read's footer
// stretch buffer held by its thread and reused, sized once (grown only for a
// stretch longer than any before on that thread), freed at the thread's exit.
#ifndef CX_WARM_HOLD_H
#define CX_WARM_HOLD_H
#include <stdlib.h>
#ifndef _WIN32
#include <pthread.h>
typedef struct {
	void *p;
	size_t cap;
} cx_warm_hold_t;
static pthread_key_t cx_warm_hold_key;
static pthread_once_t cx_warm_hold_once = PTHREAD_ONCE_INIT;
static void cx_warm_hold_free(void *v) {
	cx_warm_hold_t *h = (cx_warm_hold_t *)v;
	if (h) {
		free(h->p);
		free(h);
	}
}
static void cx_warm_hold_init(void) { pthread_key_create(&cx_warm_hold_key, cx_warm_hold_free); }
// a buffer of at least n bytes this thread holds; *fresh = 1 when malloc'd by this call
static void *cx_warm_hold_buf(size_t n, int *fresh) {
	*fresh = 0;
	pthread_once(&cx_warm_hold_once, cx_warm_hold_init);
	cx_warm_hold_t *h = (cx_warm_hold_t *)pthread_getspecific(cx_warm_hold_key);
	if (!h) {
		h = (cx_warm_hold_t *)calloc(1, sizeof(cx_warm_hold_t));
		if (!h) return NULL;
		pthread_setspecific(cx_warm_hold_key, h);
	}
	if (h->cap < n) {
		// sized once: four 64 KiB footer blocks, or n rounded up to 64 KiB
		size_t c = (n + 65535) & ~(size_t)65535;
		if (c < 262144) c = 262144;
		free(h->p);
		h->p = malloc(c);
		h->cap = h->p ? c : 0;
		*fresh = 1;
	}
	return h->p;
}
#else
static void *cx_warm_hold_buf(size_t n, int *fresh) { *fresh = 0; return NULL; }
#endif
#endif
