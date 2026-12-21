/* cx_native_gc.h — the collector linkage for C emitted from the resolution IR
 * (cx-private#1934 s2b, NATV-18; the rules fable-1910 posted on #1934 and
 * compiled_def.v cites). The emitter targets this header for every heap store,
 * loop back-edge and thread it creates; core's cx_native.h includes it. The
 * fork's own C ABI (thirdparty/vgc/vgc_native.h, cx-home/v#47, on the pin
 * since fork 4692993ef4) is the authority for the gate's text, the thread
 * attach, the safe region and the poll; this header carries the same gate and
 * declares the fork's exports itself so a unit builds without that header
 * (libcx's ABI register lists every symbol named here), and prefers the
 * fork's names when VGC_NATIVE_H is defined (include it first).
 *
 * THE FOUR RULES (what the collector needs from native code, nothing more):
 *
 *  1. FRAME SLOTS live in C locals (registers, the C stack) of a REGISTERED
 *     thread, or in memory the collector scans (a V-allocated struct or
 *     array, a pinned block). Never in malloc(3)/mmap memory, never in a
 *     static table (the data segment is scanned, but __DATA_CONST is not and
 *     a masked/offset pointer is invisible), never in a makecontext stack.
 *     The scan is conservative: every word of [sp, stack base] plus the
 *     callee-saved registers, C frames included — no frame maps, no shadow
 *     stack. A slot whose IR kind is imm (CSlotKind.imm: a number or bool)
 *     holds no reference and may live anywhere. A slot holds the POINTER
 *     ITSELF: never masked, tagged, offset or packed — the C compiler keeps
 *     the form it is given, and a conservative scan recognises only the
 *     plain address (the native_linkage test's masked handoff lost 8/8
 *     until its thread unmasked before the wait).
 *
 *  2. HEAP STORES of a reference into a collector-managed object go through
 *     CX_STORE_REF: the one-range gate cgen emits as vgc_wb_gate, then the
 *     store. The base is what cgen passes — the struct pointer for a field,
 *     the array's data pointer for an element — never the slot's address.
 *     A store of an imm value, a store into a C local, and a store into a
 *     freshly allocated object that no older object reaches yet need no gate
 *     (alloc-black), but the gate is cheap (one compare, taken only while a
 *     concurrent mark or the permanent generation makes it matter): emit it
 *     on every ref store and let the IR's imm kind elide the rest.
 *
 *  3. LOOP BACK-EDGES poll CX_SAFEPOINT. A native loop that never polls is
 *     still sound (the stop's bounded park wait falls back to suspending the
 *     thread), it only lengthens its pause share; the poll makes the pause
 *     cooperative. The poll body is the fork's (vgc_native_poll in
 *     vgc_native.h, VGC_NATIVE_POLL; on the pin since 4692993ef4): a unit
 *     that includes vgc_native.h first polls; without it the macro is a
 *     no-op and soundness rests on the suspend fallback (the native_linkage
 *     test's loop mode holds the fallback to its bound).
 *
 *  4. THREADS the native code creates call CX_THREAD_ATTACH before they hold
 *     a reference (a thread the runtime did not start is invisible until it
 *     allocates: not parked, not suspended, its stack never scanned). The
 *     fork exports vgc_thread_attach (idempotent: 1 = registered by this
 *     call, 0 = already registered) and vgc_thread_detach; the runtime adds
 *     no attach of its own (an earlier cut exported cx_native_thread_attach
 *     for a pin without the fork's; that pin is gone and the libcx surface
 *     stays the fork's nine names). Blocking calls that may outlive a stop
 *     wrap CX_SAFE_ENTER/CX_SAFE_EXIT (vgc_native_safe_enter/exit, the
 *     libcx ABI's safe region; cx-private#316).
 */
#ifndef CX_NATIVE_GC_H
#define CX_NATIVE_GC_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#define CX_NATIVE_GC_ABI 1

/* Rule 2: the store gate. The two globals and the slow path are the fork's
 * (builtin: vgc_wb_lo, vgc_wb_len, vgc_wb_store); the inline test is the one
 * cgen emits, byte for byte — a fork test holds the two equal (cx-home/v#47). */
#ifdef VGC_NATIVE_H
#define cx_native_wb_gate(p) vgc_native_wb_gate((void*)(p))
#else
extern size_t vgc_wb_lo;
extern size_t vgc_wb_len;
void vgc_wb_store(void* obj);
static inline void cx_native_wb_gate(void* p) {
	if (__builtin_expect((size_t)(uintptr_t)p - vgc_wb_lo < vgc_wb_len, 0)) vgc_wb_store(p);
}
#endif
#define CX_STORE_REF(base, lvalue, value) \
	do { cx_native_wb_gate((void*)(base)); (lvalue) = (value); } while (0)

/* Rule 3: the back-edge poll. */
#if defined(VGC_NATIVE_H) && defined(VGC_NATIVE_POLL)
#define CX_SAFEPOINT() vgc_native_poll()
#else
#define CX_SAFEPOINT() ((void)0)
#endif

/* Rule 4: threads and blocking regions. */
#ifdef VGC_NATIVE_H
#define CX_THREAD_ATTACH() ((void)vgc_thread_attach())
#define CX_THREAD_DETACH() vgc_thread_detach()
#define CX_SAFE_ENTER() vgc_native_safe_enter()
#define CX_SAFE_EXIT() vgc_native_safe_exit()
#else
/* The fork's exports, declared here as vgc_native.h declares them (the
 * runtime built with -gc e exports all four on the pin; the libcx ABI gate
 * holds them on its register). */
int vgc_thread_attach(void);
void vgc_thread_detach(void);
void vgc_native_safe_enter(void);
void vgc_native_safe_exit(void);
#define CX_THREAD_ATTACH() ((void)vgc_thread_attach())
#define CX_THREAD_DETACH() vgc_thread_detach()
#define CX_SAFE_ENTER() vgc_native_safe_enter()
#define CX_SAFE_EXIT() vgc_native_safe_exit()
#endif

#ifdef __cplusplus
}
#endif
#endif /* CX_NATIVE_GC_H */
