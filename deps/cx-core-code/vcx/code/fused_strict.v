@[has_globals]
module code

import cx
import os

// fused_strict.v — CX_STRICT_FALLBACK=1: a fall-back refuses instead of running slowly.
//
// A comprehension whose first generator walks a shaped record list of fused_min_rows rows or
// more is the fused passes' work (fused_list.v, fused_join.v, fused_select.v, fused_map.v,
// fused_project.v, the grouped pass over a file). When none of them takes it, the walker runs it
// — the right answer, 17–65x slower than the kernels, and nothing said so. Under the flag that
// walk refuses at once instead: one line on stderr,
//
//   cx: fell back: <shape> at <line>:<col> (CX_STRICT_FALLBACK)
//
// and exit status 3, the status CX_NATIVE_STRICT's check uses for the native tier's fall-back
// (native_backend_notd_wasm32_emcc.v). The flag arms that check too, so one flag refuses both
// fall-backs: the cx pivots kernels to the walker, and native code to the interpreter (the
// latter only when the native tier is on; CX_NATIVE=0 runs are graded on the kernels alone).
// A list under fused_min_rows rows is the walker's by design and never refuses, and so is a
// comprehension that performs an effect for each row (cx-core-code#285); CX_FUSED=0 (the
// differential corpus's walker side) turns the check off, as it turns the kernels off.
//
// The check-no-fallback step (cx-private scripts/check_no_fallback.cx) runs the cx pivots corpus
// (the H2O 15 + TPC-H 22 queries the like-for-like cells run) under the flag and lists every
// query that refuses.
const fused_strict_fallback = os.getenv('CX_STRICT_FALLBACK') !in ['', '0']

// g_fused_strict_report gives the flag its server meaning (https://github.com/cx-home/cx-platform-store/issues/113):
// set (store-serve sets it once at start, before any listener accepts), a fall-back writes the
// same one line and the walker runs the comprehension — no fflush(NULL), no exit. Unset, the
// batch meaning above: the line and exit status 3. A server must not exit (every session would
// end with it), and fflush(NULL) waits on the lock of every open stream — a thread parked in a
// read on stdin (store-serve's --exit-on-stdin-eof tether) holds stdin's until the drain.
// Block form, no initializer (api.v's note).
__global (
	g_fused_strict_report bool
)

// fused_strict_check refuses F's walk when the flag is set and F's first generator walks a shaped
// record list the kernels should have taken. WHY names the path that reached the walker. With
// g_fused_strict_report set it reports the same line and returns, and the walker runs F.
fn fused_strict_check(f cx.ProgramForComp, mut env MatchEnv, why string) {
	if !fused_strict_fallback || fused_off || g_fused_force_off || f.clauses.len == 0 {
		return
	}
	l := fj_list_of(f.clauses[0], mut env) or { return }
	if l.len() < fused_min_rows {
		return
	}
	// cx-core-code#285: a comprehension that performs an effect for each row is the walker's by
	// design — the effects run once per row, in order, and no kernel performs one (TPC-H q11's
	// output loop, [yield [$env:write-line …]] over its shaped result)
	if fused_strict_per_row_effect(f) {
		return
	}
	line := 'cx: fell back: ${fused_strict_shape(f, l.len(), why)} at ${f.pos.line}:${f.pos.col} (CX_STRICT_FALLBACK)'
	if g_fused_strict_report {
		// a server's meaning (cx-platform-store#113): the line, then the walker answers
		eprintln(line)
		return
	}
	C.fflush(unsafe { nil })
	eprintln(line)
	C.fflush(unsafe { nil })
	exit(3)
}

// fused_strict_per_row_effect reports whether F's clauses or yield reach an impure builtin or
// directive (node_calls_impure_builtin's walk) anywhere but the first generator's source, which
// is evaluated once, before the rows.
fn fused_strict_per_row_effect(f cx.ProgramForComp) bool {
	impure_dirs := impure_dirs_ro()
	for item in cx.for_comp_children(f) {
		if item.role == .clause_source && item.clause_idx == 0 {
			continue
		}
		if walk_impure(item.node, impure_dirs) {
			return true
		}
	}
	return false
}

// fused_strict_shape names the comprehension's shape: its clause kinds in written order (a
// [join] generator as join), the yield's form, the rows and the path that ran it.
fn fused_strict_shape(f cx.ProgramForComp, rows int, why string) string {
	mut ks := []string{cap: f.clauses.len}
	for c in f.clauses {
		ks << if c.join { 'join' } else { c.kind.str() }
	}
	return '[?for ${ks.join(' ')}] yield=${f.yield_form} rows=${rows} (${why})'
}
