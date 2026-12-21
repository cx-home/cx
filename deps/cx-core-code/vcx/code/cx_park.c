// cx_park.c — a channel parker's sleep and wake on one 32-bit word
// (cx-core-code#133): one kernel call a side, no mutex. macOS: the
// __ulock_wait / __ulock_wake calls libc++'s atomic wait is built on;
// Linux: a private futex. Elsewhere cx_park_ok() answers 0 and the parker
// keeps its pthread mutex + cond.
#include <stdint.h>
#include <errno.h>
#if defined(__APPLE__)
extern int __ulock_wait(uint32_t operation, void *addr, uint64_t value, uint32_t timeout_us);
extern int __ulock_wake(uint32_t operation, void *addr, uint64_t wake_value);
#define CX_UL_COMPARE_AND_WAIT 1
#define CX_ULF_NO_ERRNO 0x01000000
static int cx_park_ok(void) { return 1; }
// sleeps while *word == expect, at most timeout_ns (capped to ~71 min)
static void cx_park_wait(uint32_t *word, uint32_t expect, uint64_t timeout_ns) {
	uint64_t us = timeout_ns / 1000;
	if (us == 0) us = 1;
	if (us > 0xffffffffull) us = 0xffffffffull;
	__ulock_wait(CX_UL_COMPARE_AND_WAIT | CX_ULF_NO_ERRNO, word, expect, (uint32_t)us);
}
static void cx_park_wake(uint32_t *word) {
	__ulock_wake(CX_UL_COMPARE_AND_WAIT | CX_ULF_NO_ERRNO, word, 0);
}
#elif defined(__linux__)
#include <linux/futex.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
static int cx_park_ok(void) { return 1; }
static void cx_park_wait(uint32_t *word, uint32_t expect, uint64_t timeout_ns) {
	struct timespec ts;
	ts.tv_sec = (time_t)(timeout_ns / 1000000000ull);
	ts.tv_nsec = (long)(timeout_ns % 1000000000ull);
	syscall(SYS_futex, word, FUTEX_WAIT_PRIVATE, expect, &ts, NULL, 0);
}
static void cx_park_wake(uint32_t *word) {
	syscall(SYS_futex, word, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
}
#else
static int cx_park_ok(void) { return 0; }
static void cx_park_wait(uint32_t *word, uint32_t expect, uint64_t timeout_ns) { (void)word; (void)expect; (void)timeout_ns; }
static void cx_park_wake(uint32_t *word) { (void)word; }
#endif
