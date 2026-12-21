@[has_globals]
module code

import cx

// call_route_test.v — https://github.com/cx-home/cx-core-code/issues/443 slice S5.
// A compiled call of an impure native looked its name up in two tables on every
// call: the declared argument-unkept natives (crun_args_unkept) and the kept routes
// (builtin_route). The call node now keeps both answers in one record (CallRoute),
// stamped with the generation of the route registrations, so a site looks its name
// up once; a registration made later moves the generation and the site asks again.
//
//   a — 1,000 calls from one site look the name up once. RED before S5: 1,000.
//   b — an argument floor declared between two calls of one site is read by the
//       next call (green before S5 too: it holds the record to its generation).

__global (
	g_crt_calls int
)

fn crt_native(name string, args []cx.Node) ?cx.Node {
	if name == 'crt-get' {
		return if args.len > 1 { args[1] } else { cx.mk_null() }
	}
	if name == 'crt-late' {
		g_crt_calls++
		if g_crt_calls == 50 {
			ring2_min_args_register({
				'crt-late': 3
			})
		}
		return cx.mk_int(g_crt_calls)
	}
	return none
}

fn crt_setup() {
	caps_set_all()
	effects_trace_disable()
	if !ring2_is_impure('crt-get') {
		ring2_builtin_register(crt_native, 'crt')
		ring2_impure_register(['crt-get', 'crt-late'])
		ring2_args_unkept_register(['crt-get', 'crt-late'])
		ring2_direct_register(['crt-get', 'crt-late'], crt_native)
		ring2_registry_seal()
	}
}

fn crt_eval(prog string) string {
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

const crt_prog = r'[?def g scope=private impure [returns any] ($n::int)
  [$count [?to-sequence [?for [in $i [$range 1 $n]] [yield [$VERB "h" "k"]]]]]]
[$g COUNT]'

fn test_a_call_site_looks_its_route_up_once() {
	crt_setup()
	g_br_lookups = 0
	g_br_probe_name = 'crt-get'
	g_br_probe = true
	got := crt_eval(crt_prog.replace('VERB', 'crt-get').replace('COUNT', '1000'))
	g_br_probe = false
	g_br_probe_name = ''
	eprintln('[call-route 1,000 calls: ${g_br_lookups} route lookups]')
	assert got == '1000', 'the walk answered ${got}'
	assert g_br_lookups == 1, '1,000 calls from one site looked the route up ${g_br_lookups} times'
}

fn test_a_floor_declared_between_two_calls_is_read_by_the_next() {
	crt_setup()
	g_crt_calls = 0
	got := crt_eval(crt_prog.replace('VERB', 'crt-late').replace('COUNT', '200'))
	assert g_crt_calls == 50, 'crt-late was entered ${g_crt_calls} times: the floor declared at its 50th call was not read'
	// the 150 refusals are items of the walk, so it still counts 200
	assert got == '200', 'the walk answered ${got}'
	one := crt_eval(r'[$crt-late "h" "k"]')
	assert one.contains('CXER0100'), 'a call under the new floor answered ${one}'
}
