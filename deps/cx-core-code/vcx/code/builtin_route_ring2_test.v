module code

import cx

// builtin_route_ring2_test.v — https://github.com/cx-home/cx-core-code/issues/413:
// a name only a ring-2 env-free pack declares (cx-platform-identity's
// `session-token-get`, under the `session` prefix it registers with
// ring2_builtin_register) had no route — no stage before the chain declares
// it and no code slot holds its family — so every call took the whole chain:
// the core match, EVERY ring-2 env dispatcher (smtp, imap, bus, fabric, …:
// a `session` bucket miss falls back to all of them), the dozen env hooks,
// and the route computed again, 13.3 K instructions a [$session-token-get]
// against 2.1 K for a pure builtin. The pack's prefix declares it to the
// env-free chain, which is in every route, so the route is the stages whose
// own declarations cover the name (none of them here) plus the chain, kept.

fn br413_pack(name string, args []cx.Node) ?cx.Node {
	if name == 'zzq413-ping' {
		return cx.mk_int(413)
	}
	return none
}

fn test_a_ring2_pack_name_asks_only_the_chain() {
	caps_set_all()
	ring2_builtin_register(br413_pack, 'zzq413')
	ring2_registry_seal()
	mut env := new_env()
	g_br_asked = 0
	g_br_probe = true
	mut last := cx.mk_int(0)
	for _ in 0 .. 1000 {
		last = dispatch_call_fallback('zzq413-ping', [], mut env) or {
			panic('zzq413-ping: no answer')
		}
	}
	g_br_probe = false
	per := f64(g_br_asked) / 1000.0
	assert last.int_value() == 413
	r := builtin_route('zzq413-ping') or {
		assert false, 'zzq413-ping has no route (the whole chain every call)'
		return
	}
	assert r.stages == br_stdlib, 'zzq413-ping route ${r.stages:x}, want the chain alone'
	assert per <= 2.0, 'zzq413-ping asked ${per} dispatchers a call, want <= 2'
}

fn test_b_an_undeclared_prefix_still_takes_the_whole_chain() {
	if _ := builtin_route('zzq413none-ping') {
		assert false, 'a name no stage and no pack declares was routed'
	}
}
