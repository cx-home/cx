/* WASM stub for <sys/syscall.h> (cx wasm build).
 *
 * V's `crypto.rand` module (the `-os linux` reading the wasm build
 * compiles under) draws entropy through a Linux syscall:
 *
 *     return syscall(SYS_getrandom, buffer, bytes_needed, 0);
 *
 * Two things have to hold for that line to WORK under emcc rather
 * than trap (#1381):
 *
 *   1. `SYS_getrandom` must be defined — emcc's sysroot has no Linux
 *      syscall numbers. 318 is the x86_64 number; it is only a token
 *      the stub below dispatches on.
 *   2. `syscall` must be DECLARED variadic where V's C calls it. musl
 *      guards its `long syscall(long, ...)` prototype behind
 *      _GNU_SOURCE/_BSD_SOURCE, which the V-emitted C does not define,
 *      so without the prototype below clang emits an implicit 4-arg
 *      call whose wasm signature (i32,i32,i32,i32)->i32 mismatches the
 *      variadic definition in syscall_stub.c; wasm-ld then links a
 *      `signature_mismatch:syscall` thunk that executes `unreachable`
 *      — the trap every entropy draw (journal/store boot token,
 *      ed25519 keypair, random-bytes) used to die on.
 *
 * syscall_stub.c serves SYS_getrandom from emscripten's getentropy()
 * (Web Crypto under the hood); every other number is -1/ENOSYS.
 */
#ifndef CX_WASM_STUB_SYS_SYSCALL_H
#define CX_WASM_STUB_SYS_SYSCALL_H

#include <unistd.h>

#ifndef SYS_getrandom
#define SYS_getrandom 318
#endif

/* Identical to musl's guarded prototype; a repeat declaration of the
 * same type is legal C, so this is harmless when _GNU_SOURCE is set. */
long syscall(long number, ...);

#endif /* CX_WASM_STUB_SYS_SYSCALL_H */
