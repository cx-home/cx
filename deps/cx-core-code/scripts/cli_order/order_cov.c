// scripts/cli_order/order_cov.c — the cli link order's training hook (cx-core-code#145). Linked into a cli built
// with -fsanitize-coverage=func,trace-pc-guard (make cli-order): each function's FIRST entry appends its address, less
// the image's slide, as one hex line to $CX_ORDER_OUT (nothing without it). scripts/cli_order/order.cx turns the lines
// into symbol names (atos) for vcx/cli.order. Compiled WITHOUT coverage (the attributes below keep the hook itself
// out of the instrumentation).
//
// The hook takes no lock (cx-private#2063): it runs at the first entry of EVERY function, on every thread, inside the
// collector's stop-the-world signal handlers too. It wrote through a stdio FILE, whose lock a thread could hold when
// the collector suspended it; the next thread to enter a function for the first time blocked on that lock and never
// reached its own suspension, and the run hung with both streams empty (box-2 13:52 'fannkuch-redux cold', 19:08
// 'warm': 30 min each, SIGTERM; box-p-h2063's stacks: a GC worker waited in flockfile for the lock a stopped thread held
// inside fprintf; vcx/tests/cli_order_hook_test.v reproduces it with thread_suspend). The descriptor is opened once, before main, by a constructor; each entry is one
// write(2) of a line formatted on the stack — async-signal-safe, no allocation, no lock.
#include <stdint.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <mach-o/dyld.h>
static int cx_cov_fd = -1;
static uintptr_t cx_cov_slide;
__attribute__((no_sanitize("coverage"), constructor(101))) static void cx_cov_open(void) {
	const char *p = getenv("CX_ORDER_OUT");
	if (!p) return;
	cx_cov_slide = (uintptr_t)_dyld_get_image_vmaddr_slide(0);
	cx_cov_fd = open(p, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
}
__attribute__((no_sanitize("coverage"))) void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
	static uint32_t n;
	if (start == stop || *start) return;
	for (uint32_t *x = start; x < stop; x++) *x = ++n;
}
__attribute__((no_sanitize("coverage"))) void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
	if (!*guard) return;
	*guard = 0;
	if (cx_cov_fd < 0) return;
	uintptr_t v = (uintptr_t)__builtin_return_address(0) - cx_cov_slide;
	char buf[24];
	int i = (int)sizeof(buf);
	buf[--i] = '\n';
	do {
		buf[--i] = "0123456789abcdef"[v & 15];
		v >>= 4;
	} while (v && i > 0);
	(void)!write(cx_cov_fd, buf + i, sizeof(buf) - (size_t)i);
}
