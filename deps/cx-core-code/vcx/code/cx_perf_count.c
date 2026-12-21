/* cx_perf_count.c — processor instructions for cx-stdlib/perf's perf:count
 * (https://github.com/cx-home/cx-private/issues/2126, piece P1). Included by
 * stdlib_perf.v. Answers -1 where the system gives no count, and perf:count
 * then leaves the `instructions` attribute out.
 *
 * macOS: proc_pid_rusage(RUSAGE_INFO_V4).ri_instructions — the process's
 *   retired instructions (every thread; the count is recorded, not judged).
 * Linux: perf_event_open(PERF_COUNT_HW_INSTRUCTIONS) on the calling thread,
 *   user space only; one descriptor a thread, opened on first use. A kernel
 *   that refuses it (perf_event_paranoid, a container) answers -1.
 * Elsewhere (Windows, wasm): -1. */

#include <stdint.h>

#if defined(__APPLE__)
#include <libproc.h>
#include <sys/resource.h>
#include <unistd.h>

static int64_t cx_perf_instructions(void) {
	struct rusage_info_v4 ri;
	if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) {
		return -1;
	}
	return (int64_t)ri.ri_instructions;
}

#elif defined(__linux__) && !defined(__EMSCRIPTEN__)
#include <linux/perf_event.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static __thread int cx_perf_fd = -2;

static int64_t cx_perf_instructions(void) {
	if (cx_perf_fd == -2) {
		struct perf_event_attr a;
		memset(&a, 0, sizeof a);
		a.type = PERF_TYPE_HARDWARE;
		a.size = sizeof a;
		a.config = PERF_COUNT_HW_INSTRUCTIONS;
		a.exclude_kernel = 1;
		a.exclude_hv = 1;
		cx_perf_fd = (int)syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
	}
	if (cx_perf_fd < 0) {
		return -1;
	}
	uint64_t v = 0;
	if (read(cx_perf_fd, &v, sizeof v) != (ssize_t)sizeof v) {
		return -1;
	}
	return (int64_t)v;
}

#else

static int64_t cx_perf_instructions(void) {
	return -1;
}

#endif
