/* cx_ffi.c — cx-stdlib/ffi's call into a C function (cx-core-code#185).

   The closed signature set (ffi.md §3) passes only int-class values (int64,
   a pointer, an int32 read from the low half) and doubles. On the two ABIs
   the cli and platform builds target — System V x86-64 and AAPCS64 (Apple's
   arm64 too) — integer-class and floating-point arguments are assigned to two
   separate register banks, each in its own order, and a non-variadic callee
   reads only the registers its parameters name. So one call shape serves the
   whole set: eight integer registers and eight double registers, filled in
   the signature's order within each class, the callee reading what it
   declares. The return is read from the integer or the float return register.
   ffi.md §3 caps a signature at eight integer-class and eight double C
   parameters, so nothing is ever passed on the stack. Windows (a different
   calling convention) does not compile this file's callers. */
#include <stdint.h>
#if !defined(_WIN32)
#include <dlfcn.h>
#endif

typedef int64_t (*cx_ffi_fi)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
	double, double, double, double, double, double, double, double);
typedef double (*cx_ffi_fd)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
	double, double, double, double, double, double, double, double);

static int64_t cx_ffi_call_i(void *f, const int64_t *i, const double *d) {
	return ((cx_ffi_fi)f)(i[0], i[1], i[2], i[3], i[4], i[5], i[6], i[7],
		d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]);
}

static double cx_ffi_call_d(void *f, const int64_t *i, const double *d) {
	return ((cx_ffi_fd)f)(i[0], i[1], i[2], i[3], i[4], i[5], i[6], i[7],
		d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]);
}

#if defined(_WIN32)
/* no in-process FFI on Windows (ffi.md §5): the verbs refuse before these run */
static void *cx_ffi_dlopen(const char *path) { (void)path; return 0; }
static void *cx_ffi_dlsym(void *h, const char *name) { (void)h; (void)name; return 0; }
static int cx_ffi_dlclose(void *h) { (void)h; return 0; }
static const char *cx_ffi_dlerror(void) { return "no in-process FFI on this platform"; }
#else
static void *cx_ffi_dlopen(const char *path) { return dlopen(path, RTLD_NOW | RTLD_LOCAL); }
static void *cx_ffi_dlsym(void *h, const char *name) { return dlsym(h, name); }
static int cx_ffi_dlclose(void *h) { return dlclose(h); }
static const char *cx_ffi_dlerror(void) { const char *e = dlerror(); return e ? e : "unknown loader error"; }
#endif
