/* WASM stub: syscall(). emcc's lean libc subset doesn't export
 * `syscall()`; V's `crypto.rand` (compiled under the wasm build's
 * `-os linux` reading) does `syscall(SYS_getrandom, buf, len, flags)`.
 *
 * SYS_getrandom is SERVED here (#1381) — from emscripten's getentropy(),
 * which is Web Crypto's getRandomValues under node and the browser — so
 * every entropy draw in the engine (the store feed's boot token behind a
 * `mem://` journal open, ed25519/x25519 keypairs, random-bytes) yields
 * real bytes instead of trapping. Every other syscall number is
 * -1/ENOSYS, which V propagates as an error.
 *
 * The signature is musl's `long syscall(long, ...)` and MUST stay
 * variadic and identical to the prototype in sys/syscall.h: a caller
 * compiled against a different shape gets a wasm-ld
 * `signature_mismatch` thunk that traps `unreachable`. */
#include <errno.h>
#include <stdarg.h>
#include <stddef.h>
#include <sys/random.h>
#include <sys/syscall.h>

long syscall(long number, ...) {
  if (number == SYS_getrandom) {
    va_list ap;
    va_start(ap, number);
    unsigned char *buf = va_arg(ap, unsigned char *);
    size_t len = va_arg(ap, size_t);
    (void)va_arg(ap, unsigned int); /* flags: GRND_* are moot here */
    va_end(ap);
    size_t done = 0;
    while (done < len) {
      size_t chunk = len - done;
      if (chunk > 256) chunk = 256; /* getentropy's per-call maximum */
      if (getentropy(buf + done, chunk) != 0) {
        return done > 0 ? (long)done : -1L; /* errno left by getentropy */
      }
      done += chunk;
    }
    return (long)done;
  }
  errno = ENOSYS;
  return -1L;
}

/* WASM stub: sem_timedwait(). emcc's single-threaded libc has no timed
 * semaphore wait; V's sync.Semaphore.timed_wait reaches it (cx #329).
 * ETIMEDOUT is the honest answer: the wait can never be satisfied by
 * another thread in a threadless build. */
int sem_timedwait(void *sem, const void *abstime) {
  (void)sem;
  (void)abstime;
  errno = ETIMEDOUT;
  return -1;
}
