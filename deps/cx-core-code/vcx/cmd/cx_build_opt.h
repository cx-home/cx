// cx_build_opt.h — cx-private#1969 (the owner's ruling FIX1969 (a), 2026-10-19): one
// question the C compiler answers about this binary, "was it built with the shipped
// optimisation?" — the `cli` target's PROD_CFLAGS (-O2 -DNDEBUG …). Both halves are
// asked: __OPTIMIZE__ alone is not enough, since the devbox clang wrapper prepends -O2
// to every build (#1227), dev builds included; NDEBUG comes only from PROD_CFLAGS.
#ifndef CX_BUILD_OPT_H
#define CX_BUILD_OPT_H
static inline int cx_build_optimized(void) {
#if defined(__OPTIMIZE__) && defined(NDEBUG)
	return 1;
#else
	return 0;
#endif
}
#endif
