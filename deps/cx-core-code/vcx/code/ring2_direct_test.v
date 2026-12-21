@[has_globals]
module code

import cx

// ring2_direct_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (an impure Ring-2 call costs 8-12 K instructions against ~3 K for a pure one).
// With the native's own work and the argument array gone, most of what a
// `$session-token-get` call has left is the walk to it: dispatch_call_fallback's
// name tests, the route, the stdlib chain's slots, then the Ring-2 bucket, where
// the session dispatcher misses before the credential dispatcher answers. A pack
// now declares the natives one function of its answers alone
// (ring2_direct_register): a call of one is handed to that function once the
// route's argument floor is read, with the arity refusal and the operand-fault
// reset the chain applies, and the walk is skipped. A declared native that
// answers none still walks the chain.
//
// The fake 'rdx' bucket holds a decoy dispatcher that counts its probes and
// answers nothing, then the one that answers `rdx-get` and `rdx-hold`.
// `rdx-get` is declared: the decoy and the stdlib chain are never asked of it.

__global (
	g_rdx_decoy_probes u64
)

fn rdx_decoy(name string, args []cx.Node) ?cx.Node {
	if name.starts_with('rdx-') {
		g_rdx_decoy_probes++
	}
	return none
}

fn rdx_native(name string, args []cx.Node) ?cx.Node {
	if name == 'rdx-get' || name == 'rdx-hold' {
		return if args.len > 1 { args[1] } else { cx.mk_null() }
	}
	if name == 'rdx-none' {
		return none
	}
	return none
}

fn rdx_eval(prog string) string {
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn test_a_declared_ring2_native_is_called_without_the_chain_walk() {
	caps_set_all()
	effects_trace_disable()
	ring2_builtin_register(rdx_decoy, 'rdx')
	ring2_builtin_register(rdx_native, 'rdx')
	ring2_impure_register(['rdx-get', 'rdx-hold'])
	ring2_direct_register(['rdx-get', 'rdx-none'], rdx_native)
	ring2_registry_seal()
	loop := '[\$count [?to-sequence [?for [in \$q [\$range 1 200]] [yield [\$VERB "h" "k"]]]]]'
	// the undeclared verb walks the chain: the decoy is asked of every call
	g_rdx_decoy_probes = 0
	g_br_every = 0
	g_br_probe = true
	held := rdx_eval(loop.replace('VERB', 'rdx-hold'))
	g_br_probe = false
	every_hold := g_br_every
	assert held == '200', 'rdx-hold answered ${held}'
	assert g_rdx_decoy_probes >= 200, 'rdx-hold asked the decoy ${g_rdx_decoy_probes} times over 200 calls'
	// the declared verb answers the same, and neither the decoy nor the stdlib
	// chain is asked of it (the program's other names may enter the chain)
	g_rdx_decoy_probes = 0
	g_br_every = 0
	g_br_probe = true
	got := rdx_eval(loop.replace('VERB', 'rdx-get'))
	g_br_probe = false
	assert got == '200', 'rdx-get answered ${got}'
	assert g_rdx_decoy_probes == 0, 'rdx-get asked the decoy ${g_rdx_decoy_probes} times'
	assert g_br_every + 200 <= every_hold, 'rdx-get entered the stdlib chain ${g_br_every} times, rdx-hold ${every_hold}'
	assert rdx_eval('[\$rdx-get "h" "v"]') == 'v'
	// a declared native that answers none walks the chain as before: no
	// dispatcher answers, so the name is refused as no callable
	assert rdx_eval('[\$rdx-none "h"]').contains('no callable'), 'rdx-none: a declared native answering none did not walk on to the refusal'
	// an argument floor is read before the direct call (cx-core-code#415)
	assert rdx_eval('[\$rdx-get]') == 'null'
}
