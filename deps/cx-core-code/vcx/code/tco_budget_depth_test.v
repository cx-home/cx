@[has_globals]
module code

import cx

// tco_budget_depth_test.v — https://github.com/cx-home/cx-core-code/issues/438
// DESIGN-438 slice S1: under an armed EvalBudget (a $perf:count) the compiled
// tree takes no call, so tco_tree_takes must answer false and the walker's
// trampoline loops a tail call at the depth it entered. Before the fix the
// tail call was made as an ordinary call that the tree then refused, nesting
// one walker level per iteration up to compiled_tail_depth (200): 201 at the
// base case of a 5,000-call loop, held for the whole run and walked by every
// collection's stack scan.

__global g_tbd_depth = i64(-1)

fn tbd_family(name string, args []cx.Node) ?cx.Node {
	if name == 'zzqtbd-depth' {
		g_tbd_depth = C.cx_call_depth()
		return cx.mk_int(0)
	}
	return none
}

// tbd_base_depth runs a tail-recursive def of `calls` calls inside a
// $perf:count and answers the call depth its base case reads.
fn tbd_base_depth(calls int) i64 {
	g_tbd_depth = -1
	prog := '[?lib "cx-stdlib/perf"]\n' +
		'[?def tl pure (\$i \$n \$a) [?if [> \$i \$n] [then [+ \$a [\$zzqtbd-depth]]] [else [\$tl [+ \$i 1] \$n [+ \$a 1]]]]]\n' +
		'[out [\$perf:count [?fn () [\$tl 1 ${calls} 0]]]]'
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	assert !got.contains('ERR'), got
	assert got.contains('steps='), got
	return g_tbd_depth
}

fn test_a_tail_loop_under_a_count_stays_at_its_entry_depth() {
	caps_set_all()
	register_stdlib_builtin('zzqtbd', tbd_family) or {}
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	shallow := tbd_base_depth(1)
	deep := tbd_base_depth(5000)
	assert shallow >= 0, 'the base case never read the depth (shallow)'
	assert deep >= 0, 'the base case never read the depth (deep)'
	// the trampoline loops at the depth of the first call: 5,000 calls read
	// what 1 call reads (201 against 2 before the fix)
	assert deep == shallow, 'base-case call depth ${deep} after 5000 tail calls, ${shallow} after 1 (the trampoline nests under the count)'
}
