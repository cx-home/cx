@[has_globals]
module code

import cx

// ring2_late_ask_test.v — https://github.com/cx-home/cx-core-code/issues/456
// (connector 61's peak: the cx binary's own text made resident): a name whose
// prefix no ring-2 pack declared — `re-group`, `cx:parse` — found no bucket in
// ring2_stdlib_builtin and was put to EVERY pack, in pass 0 of the chain ahead
// of the code slot (re) or the codec that answers it: 377 pack asks in the
// graded connector run, each pack's dispatcher made resident. The rows: such
// a name is answered by its code dispatcher with no pack asked; a name only a
// pack answers, under a prefix it did not declare, is still answered by it;
// a declared prefix's pack is asked as before.

__global g_r456_asked = 0

fn r456_pack(name string, args []cx.Node) ?cx.Node {
	g_r456_asked++
	if name == 'zzq456-ping' || name == 'zzq456undeclared-ping' {
		return cx.mk_int(456)
	}
	return none
}

fn r456_setup() {
	caps_set_all()
	ring2_builtin_register(r456_pack, 'zzq456')
	ring2_registry_seal()
}

fn test_a_code_answered_name_with_no_pack_prefix_asks_no_pack() {
	r456_setup()
	mut env := new_env()
	for name, args in {
		're-escape': [cx.mk_string('a.b')]
		'cx:parse':  [cx.mk_string('[a 1]')]
	} {
		g_r456_asked = 0
		r := dispatch_call_fallback(name, args, mut env) or { panic('${name}: no answer') }
		assert !is_err_value(r), '${name}: ${r}'
		assert g_r456_asked == 0, '${name} asked a ring-2 pack that did not declare its prefix ${g_r456_asked} time(s): the code dispatcher answers it'
	}
}

fn test_b_a_name_only_a_pack_answers_is_still_answered() {
	r456_setup()
	mut env := new_env()
	for name in ['zzq456-ping', 'zzq456undeclared-ping'] {
		g_r456_asked = 0
		r := dispatch_call_fallback(name, [], mut env) or { panic('${name}: no answer') }
		assert r.int_value() == 456, '${name} = ${r}'
		assert g_r456_asked >= 1
	}
	r := stdlib_builtin_chain_every('zzq456undeclared-ping', [], BuiltinRoute{}) or {
		panic('chain: no answer')
	}
	assert r.int_value() == 456, 'the chain still asks the packs last for an undeclared prefix'
	if _ := stdlib_builtin_chain_every('zzq-none', [cx.mk_string('x')], BuiltinRoute{}) {
		assert false, 'zzq-none answered'
	}
}
