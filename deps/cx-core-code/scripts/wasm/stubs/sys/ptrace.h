/* WASM stub for <sys/ptrace.h>.
 *
 * V's `os` module pulls in ptrace through its parent-process-attach
 * helper. Cx code doesn't call into this path, but the V-emitted C
 * references the symbols statically so they must link. emcc has no
 * ptrace; this stub satisfies the compile + link surface and aborts
 * if invoked (which the 16-symbol playground surface never does).
 */
#ifndef CX_WASM_STUB_PTRACE_H
#define CX_WASM_STUB_PTRACE_H

#include <stddef.h>

#define PTRACE_ATTACH 16
#define PTRACE_DETACH 17

/* Returns -1 (failure) for any call. The V `os` code under emcc
 * never reaches this — the symbol just needs to link. */
static inline long ptrace(int request, int pid, void *addr, void *data) {
  (void)request; (void)pid; (void)addr; (void)data;
  return -1L;
}

#endif /* CX_WASM_STUB_PTRACE_H */
