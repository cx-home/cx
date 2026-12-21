module code

import time

// compiled_bfn_map_route_test.v — https://github.com/cx-home/cx-core-code/issues/373
// / #384 (design C1 + C2 of https://github.com/cx-home/cx-core-code/issues/371):
// a compiled call of a one-key map verb is answered by the map family's own
// stage, as the walker answers it (eval_call_special_head asks
// eval_map_builtin before any other stage for a `map-` name). Before,
// exec_call_bfn sent it to dispatch_call_fallback, whose module chain answered
// [$map-get …] from stdlib_re's generic accessor after asking every other
// module (13,600 instructions a call) and did not answer [$map-contains …] at
// all — the call bailed, and the comprehension ran on the walker. g_cdr_probe
// counts exec_call_bfn's answers and those the map stage gave.

fn cbm_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('walk', 'walk${u}')
}

fn cbm_run(verb string, n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	call := if verb == 'map-get' {
		'[\$map-get \$m "one"]'
	} else {
		'[?if [\$map-contains \$m "one"] [then 1] [else 0]]'
	}
	prog := cbm_u('[?def walk (\$n \$m) [?loop [= \$i 0] [?if [= \$i \$n] [then [break \$i]] [else [continue [+ \$i ${call}]]]]]]\n' +
		'[\$walk ${n} {one: 1, two: 2, three: 3}]')
	g_cdr_probe = true
	b0 := g_cdr_bfn
	m0 := g_cdr_map
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_cdr_probe = false
	return got.trim_space(), g_cdr_bfn - b0, g_cdr_map - m0
}

fn test_a_compiled_one_key_map_call_is_answered_by_the_map_stage() {
	if compiled_off_skip(@FN) {
		return
	}
	for verb in ['map-get', 'map-contains'] {
		cbm_run(verb, 10)
		got, bfn, by_map := cbm_run(verb, 10_000)
		assert got == '10000', '${verb}: ${got}'
		assert bfn >= 9_000, '${verb}: only ${bfn} of 10,000 calls were answered on the compiled path (exec_call_bfn)'
		assert by_map >= 9_000, '${verb}: only ${by_map} of 10,000 compiled calls were answered by the map stage (eval_map_builtin)'
	}
}
