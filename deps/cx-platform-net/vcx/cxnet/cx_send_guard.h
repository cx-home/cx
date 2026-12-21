#ifndef CX_SEND_GUARD_H
#define CX_SEND_GUARD_H
// cx_send_guard.h — the serve path's socket sends, one thread at a time on
// darwin (cx-platform-xap#20's 10,000-connection TLS row).
//
// Darwin hands every loopback packet to ONE kernel input thread, through a
// queue of net.link.generic.system.rcvq_maxlen (256) packets; what arrives
// while the queue is full is dropped. A collection pause stops the reactors
// and the executors together (~8 ms, ~14 a second at 10k connections); the
// requests that arrive meanwhile are read in one batch when it ends, and the
// executors — sixteen of them — then send their responses at once, faster
// than that thread drains. TCP repairs the drops by retransmission timeouts
// (200 ms and up, doubling), and the repair work slows the input thread
// further: measured at 10k TLS connections, 16 % of the loopback packets were
// lost for the whole run, ~3 % of requests waited more than 900 ms, and some
// connections were never answered before the idle timeout. With one sender
// at a time the burst is paced by one thread's send(2), which that input
// thread keeps up with (no loss in any run; 82k req/s, p99 133 ms).
//
// Every send goes through cx_send_guarded: the cleartext write_all_fd and the
// TLS record writer (cx_tls_bio_send, the mbedtls bio of cx_tls_reactor.h).
// An executor's TLS response does not wait for it on darwin: its records are
// queued for ONE sender thread that sends them under this guard
// (cx_tls_reactor.h, cx-platform-net#21).
// MSG_DONTWAIT: a send never blocks while it holds the guard, whatever the
// descriptor's mode (the caller's EAGAIN wait runs outside it). The in-flight
// count and its peak are kept on every platform (the test reads them); only
// darwin serializes — Linux queues loopback packets per CPU.
//
// The guard is an os_unfair_lock taken after a short spin, not a pthread
// mutex (cx-private#1910). Darwin's default pthread mutex (FAIRSHARE) hands
// the lock to the longest waiter on unlock, so once the senders contend
// every send waits for a sleeping thread to wake up and run: at 8 executors
// on a loaded box the echo row fell from 95k to 47k req/s (51 -> 80 CPU us
// per request), and eight writers took 4x one writer's time for the same
// sends. An unfair lock lets the running thread take it again, and a waiter
// spins for about one send's time before it sleeps; sends are still one at a
// time (the peak is 1).
#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/types.h>
#ifndef _WIN32
#include <sys/socket.h>
#include <unistd.h>
#endif

#if defined(__APPLE__)
#define CX_SEND_GUARD_SERIAL 1
#else
#define CX_SEND_GUARD_SERIAL 0
#endif

#ifdef MSG_NOSIGNAL
#define CX_SEND_FLAGS (MSG_DONTWAIT | MSG_NOSIGNAL)
#elif defined(MSG_DONTWAIT)
#define CX_SEND_FLAGS MSG_DONTWAIT
#else
#define CX_SEND_FLAGS 0
#endif

static atomic_int cx_send_inflight;
static atomic_int cx_send_peak;
// cx_send_calls — send(2) calls the serve path made (every platform; the TLS
// handshake test reads it: cx-platform-net#29, a handshake's records leave in
// one send per flight)
static atomic_long cx_send_calls;

// cx_ulock — a lock for short critical sections that many threads contend
// for: on darwin an os_unfair_lock taken after spinning ~10 us (a FAIRSHARE
// pthread mutex hands the lock to the longest waiter, so contended sections
// queue behind wake-ups — cx-private#1910); elsewhere a pthread mutex, whose
// default already lets the running thread take it again. The send guard and
// the inbound limiter's buckets (http.md §14.4) use it.
#include <stdlib.h>
#if defined(__APPLE__)
#include <mach/mach_time.h>
#include <os/lock.h>
typedef struct {
	os_unfair_lock l;
} cx_ulock;
#define CX_ULOCK_INIT {OS_UNFAIR_LOCK_INIT}
#else
#include <pthread.h>
typedef struct {
	pthread_mutex_t m;
} cx_ulock;
#define CX_ULOCK_INIT {PTHREAD_MUTEX_INITIALIZER}
#endif

#if defined(__aarch64__) || defined(__arm64__)
#define CX_SEND_RELAX() __asm__ volatile("yield")
#elif defined(__x86_64__) || defined(__i386__)
#define CX_SEND_RELAX() __asm__ volatile("pause")
#else
#define CX_SEND_RELAX() ((void) 0)
#endif

#if defined(__APPLE__)
static uint64_t cx_ulock_spin_ticks;
#endif

static void cx_ulock_lock(cx_ulock *u) {
#if defined(__APPLE__)
	if (os_unfair_lock_trylock(&u->l)) {
		return;
	}
	uint64_t spin = cx_ulock_spin_ticks;
	if (spin == 0) {
		mach_timebase_info_data_t tb;
		mach_timebase_info(&tb);
		spin = (uint64_t) 10000 * tb.denom / tb.numer;
		cx_ulock_spin_ticks = spin == 0 ? 1 : spin;
	}
	uint64_t t0 = mach_absolute_time();
	do {
		CX_SEND_RELAX();
		if (os_unfair_lock_trylock(&u->l)) {
			return;
		}
	} while (mach_absolute_time() - t0 < spin);
	os_unfair_lock_lock(&u->l);
#else
	pthread_mutex_lock(&u->m);
#endif
}

static void cx_ulock_unlock(cx_ulock *u) {
#if defined(__APPLE__)
	os_unfair_lock_unlock(&u->l);
#else
	pthread_mutex_unlock(&u->m);
#endif
}

// cx_ulock_new — a heap lock for a V struct to hold as a voidptr (never freed:
// its owner lives as long as the listener).
static void *cx_ulock_new(void) {
	cx_ulock *u = (cx_ulock *) malloc(sizeof(cx_ulock));
	if (u != NULL) {
		cx_ulock z = CX_ULOCK_INIT;
		*u = z;
	}
	return u;
}

static void cx_ulock_lock_p(void *u) {
	cx_ulock_lock((cx_ulock *) u);
}

static void cx_ulock_unlock_p(void *u) {
	cx_ulock_unlock((cx_ulock *) u);
}

#if CX_SEND_GUARD_SERIAL
static cx_ulock cx_send_lock = CX_ULOCK_INIT;
#endif

// cx_send_guard_waits_tl — the sends this thread made after finding the guard
// held (it then spun, or slept in the kernel, for it). The TLS record test
// reads its reactor threads' (cx-platform-net#29: sixteen reactors
// handshaking a wave waited here for every record they wrote).
static _Thread_local long cx_send_guard_waits_tl;

// cx_send_guarded — send(2) of up to `n` bytes on socket `fd` (write(2) when
// `fd` is not a socket): the byte count, or -1 with errno set.
static long cx_send_guarded(int fd, const void *buf, size_t n) {
#if CX_SEND_GUARD_SERIAL
#if defined(__APPLE__)
	if (!os_unfair_lock_trylock(&cx_send_lock.l)) {
		cx_send_guard_waits_tl++;
		cx_ulock_lock(&cx_send_lock);
	}
#else
	if (pthread_mutex_trylock(&cx_send_lock.m) != 0) {
		cx_send_guard_waits_tl++;
		cx_ulock_lock(&cx_send_lock);
	}
#endif
#endif
	atomic_fetch_add_explicit(&cx_send_calls, 1, memory_order_relaxed);
	int k = atomic_fetch_add(&cx_send_inflight, 1) + 1;
	int p = atomic_load(&cx_send_peak);
	while (k > p && !atomic_compare_exchange_weak(&cx_send_peak, &p, k)) {
	}
#ifdef _WIN32
	long r = (long) send(fd, (const char *) buf, (int) n, 0);
#else
	long r = (long) send(fd, buf, n, CX_SEND_FLAGS);
	if (r < 0 && errno == ENOTSOCK) {
		r = (long) write(fd, buf, n);
	}
#endif
	int e = errno;
	atomic_fetch_sub(&cx_send_inflight, 1);
#if CX_SEND_GUARD_SERIAL
	cx_ulock_unlock(&cx_send_lock);
#endif
	errno = e;
	return r;
}

// cx_send_try_guarded — cx_send_guarded when the guard is free at once, else
// -2 without sending (cx-platform-net#25: an uncontended TLS write goes out on
// its writer instead of waking the darwin sender thread).
static long cx_send_try_guarded(int fd, const void *buf, size_t n) {
#if CX_SEND_GUARD_SERIAL
#if defined(__APPLE__)
	if (!os_unfair_lock_trylock(&cx_send_lock.l)) {
		return -2;
	}
#else
	if (pthread_mutex_trylock(&cx_send_lock.m) != 0) {
		return -2;
	}
#endif
#endif
	atomic_fetch_add_explicit(&cx_send_calls, 1, memory_order_relaxed);
	int k = atomic_fetch_add(&cx_send_inflight, 1) + 1;
	int p = atomic_load(&cx_send_peak);
	while (k > p && !atomic_compare_exchange_weak(&cx_send_peak, &p, k)) {
	}
#ifdef _WIN32
	long r = (long) send(fd, (const char *) buf, (int) n, 0);
#else
	long r = (long) send(fd, buf, n, CX_SEND_FLAGS);
	if (r < 0 && errno == ENOTSOCK) {
		r = (long) write(fd, buf, n);
	}
#endif
	int e = errno;
	atomic_fetch_sub(&cx_send_inflight, 1);
#if CX_SEND_GUARD_SERIAL
	cx_ulock_unlock(&cx_send_lock);
#endif
	errno = e;
	return r;
}

// cx_send_guard_peak — the most sends observed in flight at once since the
// last reset; cx_send_guard_serial — whether this build serializes them.
static int cx_send_guard_peak(void) {
	return atomic_load(&cx_send_peak);
}

static void cx_send_guard_reset(void) {
	atomic_store(&cx_send_peak, 0);
}

static int cx_send_guard_serial(void) {
	return CX_SEND_GUARD_SERIAL;
}
#endif
