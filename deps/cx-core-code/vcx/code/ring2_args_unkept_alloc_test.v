module code

import cx
import time

// ring2_args_unkept_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (an impure Ring-2 call costs 8-12 K instructions against ~3 K for a pure one).
// A compiled effectful run gave every impure call a heap array for its
// arguments (exec_call_e_a: `[]cx.Node{len: nk}`) unless the native was one of
// the db pack's statements (crun_args_unkept), which take the run's own slots.
// Of a `$session-token-get` call in a per-item yield run, the array and the
// collections it tripped were 107 of the call's 421 samples (conn-b3's profile,
// 443#issuecomment-7729065020). A pack now declares the natives that keep no
// reference to their argument array (ring2_args_unkept_register), and those take
// the slots too.
//
// The fake pack answers two impure verbs with one function: `rau-get` is
// declared, `rau-hold` is not. The same loop over each, 100 and 1,100 items, the
// thread's allocated bytes compared: the declared verb allocates no argument
// array an item.

fn rau_native(name string, args []cx.Node) ?cx.Node {
	if name == 'rau-get' || name == 'rau-hold' {
		if args.len < 2 {
			return cx.mk_null()
		}
		return args[1]
	}
	return none
}

fn rau_alloc(verb string, n int) (string, u64, u64) {
	u := '${time.now().unix_nano()}x${time.sys_mono_now()}'
	prog := '[\$count [?to-sequence [?for [in \$q [\$range 1 ${n}]] [yield [\$${verb} "h${u}" "k"]]]]]'
	r0 := compiled_def_runs()
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	return got.trim_space(), alloc, compiled_def_runs() - r0
}

fn rau_per_item(verb string) (u64, u64) {
	small, a_small, _ := rau_alloc(verb, 100)
	big, a_big, runs := rau_alloc(verb, 1100)
	assert small == '100', '${verb} 100: ${small}'
	assert big == '1100', '${verb} 1100: ${big}'
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	return extra / 1000, runs
}

fn test_a_declared_ring2_native_takes_the_runs_argument_slots() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	ring2_builtin_register(rau_native, 'rau')
	ring2_impure_register(['rau-get', 'rau-hold'])
	ring2_args_unkept_register(['rau-get'])
	ring2_registry_seal()
	rau_alloc('rau-get', 10)
	rau_alloc('rau-hold', 10)
	get, runs_get := rau_per_item('rau-get')
	hold, runs_hold := rau_per_item('rau-hold')
	assert runs_get >= 1000, 'rau-get did not run on the compiled tree (${runs_get} compiled runs)'
	assert runs_hold >= 1000, 'rau-hold did not run on the compiled tree (${runs_hold} compiled runs)'
	// the undeclared verb's array of two arguments is >= 2 nodes an item
	saved := if hold > get { hold - get } else { u64(0) }
	assert saved >= 2 * sizeof(cx.Node), 'declared ${get} B an item, undeclared ${hold} B: ${saved} B apart (a node is ${sizeof(cx.Node)} B) — the declared native still takes an argument array'
}
