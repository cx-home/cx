module code

import cx

// builtin_dispatch_gate_test.v — https://github.com/cx-home/cx-core-code/issues/383:
// every builtin call paid a name search before its work. stdlib_builtin_chain_every
// put the name to every module's dispatcher in chain order (math's carve-outs
// and match first), and ring2_stdlib_builtin_env_main built an empty array for
// each prefix bucket it did not hold — under vgc `[]T{}` allocates — so a pure-cx
// validation pass spent ~9 % of its samples finding callees (store#150's
// audit:emit, box-p, 4,557 samples: chain_every 521 with ~203 probe misses,
// ring2_env_main 210 with 73 in the allocator).
//   a — the ring-2 env probe allocates nothing for a name no bucket holds
//   b — a name's family opens exactly the slots that declare it (code_slots),
//       a family no slot declares opens none, and the chain still answers

// a: before, two empty arrays a call (one per bucket the index lacks)
fn test_a_the_ring2_env_probe_allocates_nothing_for_a_name_it_does_not_hold() {
	mut env := new_env()
	args := [cx.mk_string('x')]
	for _ in 0 .. 50 {
		if _ := ring2_stdlib_builtin_env_main('zzq-none', args, mut env) {
			assert false, 'zzq-none answered'
		}
	}
	calls := 2000
	before := gc_total_allocated()
	for _ in 0 .. calls {
		if _ := ring2_stdlib_builtin_env_main('zzq-none', args, mut env) {
			assert false, 'zzq-none answered'
		}
	}
	per := (gc_total_allocated() - before) / u64(calls)
	assert per == 0, 'the ring-2 env probe allocated ${per} bytes a call for a name it does not hold'
}

fn test_b_a_names_family_opens_only_the_slots_that_declare_it() {
	for name, want in {
		'math-abs':        ['math']
		'str-upper':       ['strings']
		'format-number':   ['format']
		'time-now':        ['time-pure', 'time-clock']
		'pdf-text':        ['pdf', 'pdf-write']
		'validate-email':  ['validate', 'similar']
		'sort':            ['similar']
		'keys':            ['csv']
		'store-put':       []string{}
		'zzq-none':        []string{}
		'-x':              []string{}
	} {
		sm := stdlib_name_slots(name)
		mut got := []string{}
		for i, s in code_slots {
			if stdlib_slot_on(sm, i) {
				got << s.name
			}
		}
		assert got == want, '${name} opens ${got}, want ${want}'
	}
	// the chain still answers through the gate
	// (math-sign: no module answers a `math-abs` — math:abs is the core \$abs)
	r := stdlib_builtin_chain_every('math-sign', [cx.mk_int(-3)], BuiltinRoute{}) or { panic('math-sign: none') }
	assert r.int_value() == -1, 'math-sign -3 = ${r}'
	if _ := stdlib_builtin_chain_every('zzq-none', [cx.mk_string('x')], BuiltinRoute{}) {
		assert false, 'zzq-none answered'
	}
	// a dispatcher that answers outside its declared families still answers:
	// re's `map-get` stand-in (family `map`, declared by no slot)
	m := cx.mk_map([cx.mk_entry('k', cx.mk_int(7))])
	g := stdlib_builtin_chain_every('map-get', [m, cx.mk_string('k')], BuiltinRoute{}) or { panic('map-get: none') }
	assert g.int_value() == 7, 'map-get k = ${g}'
}
