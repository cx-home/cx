@[has_globals]
module code

import sync
import time

// ── the in-memory tcc build (cx-private#2088, the wall clause) ──────────────
// The run-time tier's first build compiles a unit with libtcc inside the cx
// process (TCC_OUTPUT_MEMORY: compile, relocate, take cxn_main) — no library
// file, no ad-hoc signature, no dlopen. tcc.exe's build wrote <key>.tcc.dylib,
// signed it (`codesign -f -s -`) and loaded it, and the first dlopen of every
// new library waits for syspolicyd's assessment of it: 160-660 ms a unit on
// box-2 11-27 against 20-50 ms of compile and 28 ms of signing; the native
// selection loaded ~950 of them a gate run, then the optimizing build's
// library of each unit again, and its wall was 1.27x the tier-off arm's. In
// memory a unit is 4 ms and nothing is signed or assessed; the optimizing
// build (native_cc_later) still replaces it later, one library a unit, as the
// tier-off build loads one.
//
// libtcc is V's (thirdparty/tcc/lib/libtcc.a beside the pinned v), linked
// into cx when the Makefile finds it (-d cx_libtcc, with -d cx_tcc_dir); a
// build without it keeps the tcc.exe build (native_tcc_build). The kit's
// lib/libtcc1.a and lib/include (native_tcc_dir) serve the compile here too.
$if cx_libtcc ? {
	#flag -I @VEXEROOT/thirdparty/tcc/include
	#flag @VEXEROOT/thirdparty/tcc/lib/libtcc.a
	#include "libtcc.h"
	// libtcc's private arena (cx-core-code#398): a build's memory leaves with
	// the build, its code block stays (cx_tcc_arena.c)
	#include "cx_tcc_arena.c"
}

@[typedef]
struct C.TCCState {}

fn C.tcc_new() &C.TCCState
fn C.tcc_delete(s &C.TCCState)
fn C.tcc_set_lib_path(s &C.TCCState, path &char)
fn C.tcc_set_error_func(s &C.TCCState, opaque voidptr, f voidptr)
fn C.tcc_set_options(s &C.TCCState, str &char) int
fn C.tcc_add_include_path(s &C.TCCState, path &char) int
fn C.tcc_add_sysinclude_path(s &C.TCCState, path &char) int
fn C.tcc_add_library_path(s &C.TCCState, path &char) int
fn C.tcc_set_output_type(s &C.TCCState, t int) int
fn C.tcc_compile_string(s &C.TCCState, buf &char) int
fn C.tcc_relocate(s &C.TCCState) int
fn C.tcc_get_symbol(s &C.TCCState, name &char) voidptr

__global (
	g_native_mem_mu     = sync.new_mutex()
	// the states whose code is in use: kept for the process (a function a
	// swap replaced may still be on a stack)
	g_native_mem_states []voidptr
	// the code blocks of the builds made through libtcc's arena (macOS,
	// cx-core-code#398): the state is gone, its block stays, kept for the
	// process for the same reason
	g_native_mem_code []NTccCode
	// g_native_mem_builds: the units built in memory (under g_native_mem_mu;
	// cx-core-code#400: a key is built once a process, not once a load)
	g_native_mem_builds u64
)

struct NTccCode {
	p   voidptr
	len i64
}

fn C.cx_ta_begin() int
fn C.cx_ta_relocate(on int)
fn C.cx_ta_keep(f voidptr) int
fn C.cx_ta_end(kept &voidptr) i64
fn C.cx_ta_on() int
fn C.cx_ta_peak() i64
fn C.cx_ta_footprint() i64

// native_tcc_mem_end ends an arena build after its state is deleted: the
// kept code block (if one was found) goes on g_native_mem_code; true when
// one was kept. Called with g_native_mem_mu held.
fn native_tcc_mem_end() bool {
	mut p := unsafe { nil }
	n := C.cx_ta_end(&p)
	if n > 0 && !isnil(p) {
		g_native_mem_code << NTccCode{
			p:   p
			len: n
		}
		return true
	}
	return false
}

// native_tcc_mem_on: cx carries libtcc, so the tier's first build is in memory
fn native_tcc_mem_on() bool {
	$if cx_libtcc ? {
		return true
	} $else {
		return false
	}
}

struct NTccErr {
mut:
	msg string
}

fn native_tcc_mem_err(opaque voidptr, msg &char) {
	mut e := unsafe { &NTccErr(opaque) }
	m := unsafe { cstring_to_vstring(msg) }
	e.msg = if e.msg == '' { m } else { e.msg + '; ' + m }
}

// native_tcc_mem compiles SRC with libtcc in this process and answers its
// cxn_main; the error names tcc's messages (a unit tcc cannot build, or one
// whose symbols do not resolve: __builtin_fma and the overflow builtins,
// which the caller then gives to the optimizing compiler, as a tcc.exe
// library that did not load was)
fn native_tcc_mem(tdir string, key string, src string) !voidptr {
	$if cx_libtcc ? {
		t0 := time.ticks()
		lib := '${tdir}/lib'
		mut e := &NTccErr{}
		// one compile at a time in the process: libtcc's own lock covers its
		// compile, and 4 ms a unit needs no more
		g_native_mem_mu.lock()
		defer {
			g_native_mem_mu.unlock()
		}
		// cx-core-code#398: on macOS the build's libtcc memory comes from a
		// region mapped for it and leaves with it (cx_tcc_arena.c); elsewhere
		// the state is kept, as before
		arena := C.cx_ta_begin() == 1
		s := C.tcc_new()
		if isnil(s) {
			if arena {
				native_tcc_mem_end()
			}
			return error('tcc: no state')
		}
		C.tcc_set_error_func(s, voidptr(e), voidptr(native_tcc_mem_err))
		C.tcc_set_lib_path(s, &char(lib.str))
		C.tcc_set_options(s, c'-w')
		C.tcc_add_library_path(s, &char(lib.str))
		C.tcc_add_sysinclude_path(s, &char('${lib}/include'.str))
		C.tcc_add_include_path(s, &char('${tdir}/include'.str))
		C.tcc_set_output_type(s, 1) // TCC_OUTPUT_MEMORY
		mut ok := C.tcc_compile_string(s, &char(src.str)) >= 0
		if ok {
			C.cx_ta_relocate(1)
			ok = C.tcc_relocate(s) >= 0
			C.cx_ta_relocate(0)
		}
		if !ok {
			C.tcc_delete(s)
			if arena {
				native_tcc_mem_end()
			}
			return error('tcc: ${e.msg}')
		}
		f := C.tcc_get_symbol(s, c'cxn_main')
		if isnil(f) {
			C.tcc_delete(s)
			if arena {
				native_tcc_mem_end()
			}
			return error('tcc: no cxn_main')
		}
		if arena {
			// the code block is the relocate-time mapping holding cxn_main;
			// none holding it = a unit this build cannot keep: refused, and
			// the optimizing compiler builds it, as for a unit tcc cannot
			kept := C.cx_ta_keep(f) == 1
			C.tcc_delete(s)
			if !native_tcc_mem_end() || !kept {
				return error('tcc: the code block of ${key} is not one mapping')
			}
		} else {
			g_native_mem_states << voidptr(s)
		}
		g_native_mem_builds++
		if native_trace {
			native_tr('cx-native: tcc built ${key} in memory in ${time.ticks() - t0} ms')
		}
		return f
	} $else {
		return error('tcc: cx has no libtcc')
	}
}

// native_tcc_mem_builds answers the units this process built in memory
// (native_loader_threads_test, cx-core-code#400)
pub fn native_tcc_mem_builds() u64 {
	g_native_mem_mu.lock()
	n := g_native_mem_builds
	g_native_mem_mu.unlock()
	return n
}
