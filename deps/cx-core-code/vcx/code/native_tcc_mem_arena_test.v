module code

// native_tcc_mem_arena_test.v — an in-memory unit build leaves its code
// block and nothing else (https://github.com/cx-home/cx-core-code/issues/398,
// DESIGN-398): libtcc's 2.4-2.7 MB of compile memory a unit stayed resident
// in the malloc magazine of whichever worker thread built it, and every
// TCCState was kept for the process, so a cold run held +4.3 MB after six
// units. Twelve units are built here through native_tcc_mem, each from its
// own thread, from one C source under twelve keys; every function is called
// after all twelve are built (its static data written, so the code block's
// data pages must still be writable and its text executable), and the
// resident set is read before and after (native_resident_bytes, so the test
// runs on main too: red there). Bar: at most 128 KB held a
// unit (the code block is 48-64 KB). Runs only in a build that carries
// libtcc (-d cx_libtcc) and says so by name in one that does not.

import strings

const ntma_units = 12
const ntma_bar_kb = i64(128)

const ntma_src = '#include <string.h>
static long ntma_calls = 0;
static const char *ntma_word = "arena";
long cxn_main(long x) {
	ntma_calls++;
	return x * 1000 + (long)strlen(ntma_word) * 10 + ntma_calls;
}
'

fn ntma_build(tdir string, k int) voidptr {
	f := native_tcc_mem(tdir, 'ntma-${k}', ntma_src) or {
		eprintln('native_tcc_mem ntma-${k}: ${err}')
		return unsafe { nil }
	}
	return f
}

type NtmaFn = fn (x i64) i64

fn ntma_call(f voidptr, x i64) i64 {
	g := NtmaFn(f)
	return g(x)
}

fn test_twelve_in_memory_builds_hold_their_code_blocks_only() {
	$if cx_libtcc ? {
		tdir := native_tcc_dir()
		if tdir == '' {
			println('skip: native_tcc_mem_arena_test: no tcc directory (lib/libtcc1.a) found')
			return
		}
		// one build first, outside the reading: libtcc's and the system's
		// one-time state (the first dyld lookups) is not a unit's
		w := ntma_build(tdir, 99)
		assert !isnil(w), 'the warm-up unit builds'
		assert ntma_call(w, 7) == 7051
		f0 := native_resident_bytes()
		mut ths := []thread voidptr{}
		for k in 0 .. ntma_units {
			ths << spawn ntma_build(tdir, k)
		}
		mut fs := []voidptr{}
		for t in ths {
			fs << t.wait()
		}
		for k, f in fs {
			assert !isnil(f), 'unit ${k} builds'
		}
		for k, f in fs {
			assert ntma_call(f, k) == i64(k) * 1000 + 51, 'unit ${k} answers on its first call'
			assert ntma_call(f, k) == i64(k) * 1000 + 52, 'unit ${k} writes its static data'
		}
		f1 := native_resident_bytes()
		if f0 == 0 {
			println('skip: native_tcc_mem_arena_test: no resident size on this system')
			return
		}
		held_kb := (f1 - f0) / 1024
		per_kb := held_kb / ntma_units
		println('native_tcc_mem_arena: ${ntma_units} units held ${held_kb} KB, ${per_kb} KB a unit (bar ${ntma_bar_kb})')
		assert per_kb <= ntma_bar_kb, '${per_kb} KB held a unit, bar ${ntma_bar_kb} KB'
	} $else {
		println('skip: native_tcc_mem_arena_test: this build carries no libtcc (-d cx_libtcc)')
	}
}

// ── DESIGN-398 addendum 2 (piece 2): an emitter-made unit builds in at most 1.5 MB of scratch ──
// The unit head (native_unit_head) included <stdint.h>, <stdlib.h>, <string.h> and <math.h>
// under tcc: the macOS SDK headers' declarations were preprocessed and tabled on every build,
// 2.37-2.49 MB of arena a unit (cx_ta_peak), on top of a running program's [par] workers —
// the cold row's excess over its CX_NATIVE_TCC=0 control (design-core398c, box-2 12-09).
// Under tcc the head carries a cx-owned prelude instead: 0.98-1.37 MB a unit.
const ntma_head_bar_kb = i64(1536)

fn test_an_emitter_unit_builds_in_a_bounded_scratch() {
	$if cx_libtcc ? {
		tdir := native_tcc_dir()
		if tdir == '' {
			println('skip: native_tcc_mem_arena_test: no tcc directory (lib/libtcc1.a) found')
			return
		}
		mut s := strings.new_builder(8192)
		native_unit_head(mut s)
		// a body that reaches the libc and libm calls the emitter makes
		s.writeln('int64_t cxn_main(int64_t x) { uint8_t b[8]; void* h = malloc(16); if (!h) return -1; memset(h, 0, 16); memcpy(b, &x, 8); memmove(h, b, 8); int64_t eq = memcmp(h, b, 8) == 0; const void* z = memchr(b, 0, 8); h = realloc(h, 32); free(h); double d = cxn_sqrt((double)x) + floor(0.5) + ceil(0.0) + trunc(0.0) + round(0.0) + fabs(0.0); return (int64_t)d * 100 + eq * 10 + (z != 0); }')
		f := native_tcc_mem(tdir, 'ntma-head', s.str()) or {
			assert false, 'the emitter-made unit builds: ${err}'
			return
		}
		peak_kb := i64(C.cx_ta_peak()) / 1024
		assert ntma_call(f, 16) == 411, 'the emitter-made unit answers'
		if peak_kb == 0 {
			println('skip: native_tcc_mem_arena_test: the build arena is not on this system')
			return
		}
		println('native_tcc_mem_arena: an emitter-made unit built in ${peak_kb} KB of arena (bar ${ntma_head_bar_kb})')
		assert peak_kb <= ntma_head_bar_kb, 'an emitter-made unit took ${peak_kb} KB of tcc scratch (bar ${ntma_head_bar_kb} KB): the unit head reads the system headers'
	} $else {
		println('skip: native_tcc_mem_arena_test: this build carries no libtcc (-d cx_libtcc)')
	}
}
