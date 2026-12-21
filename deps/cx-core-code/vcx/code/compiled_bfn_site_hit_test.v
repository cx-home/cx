module code

import time

// compiled_bfn_site_hit_test.v — https://github.com/cx-home/cx-core-code/issues/384
// (design C1 of https://github.com/cx-home/cx-core-code/issues/371, "the bfn
// site hit"): a compiled call of a builtin that no def and no binding names
// (exec_call_bfn: [$map-get $m k] in a def's body) asked the defining scope's
// tables for its name at every call — call_d_unbound's bindings test, then
// call_d_resolve (which keeps no record for a name that resolves to no def, so
// it resolved again), then exec_call_bfn's own bindings test and resolution:
// about six hash lookups a call before the builtin was reached. The site keeps
// the "not a def, not bound" answer under the stamp CCallHit already uses (the
// defining scope at its write count and closure-table size), so a run of
// 10,000 such calls asks the tables a handful of times, not once a call.
// g_cdr_probe counts the lookups made by name (those no site record answered)
// and the calls exec_call_bfn answered.

fn cbs_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('walk', 'walk${u}')
}

fn cbs_run(n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cbs_u('[?def walk (\$n \$m) [?loop [= \$i 0] [?if [= \$i \$n] [then [break \$i]] [else [continue [+ \$i [\$map-get \$m "one"]]]]]]]\n' +
		'[\$walk ${n} {one: 1, two: 2, three: 3}]')
	g_cdr_probe = true
	l0 := g_cdr_by_name
	b0 := g_cdr_bfn
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_cdr_probe = false
	return got.trim_space(), g_cdr_by_name - l0, g_cdr_bfn - b0
}

fn test_a_compiled_builtin_call_site_asks_the_scope_tables_once_not_every_call() {
	if compiled_off_skip(@FN) {
		return
	}
	cbs_run(10)
	got, lookups, bfn := cbs_run(10_000)
	assert got == '10000', got
	// the calls took the compiled builtin path (a walker run would answer
	// the same and prove nothing about the site)
	assert bfn >= 9_000, 'only ${bfn} of 10,000 [\$map-get] calls were answered by exec_call_bfn'
	// a record per site per scope, at most crun_chit_cap of them, and the
	// first run's own resolutions: far under one lookup a call
	assert lookups <= 64, '10,000 compiled [\$map-get] calls made ${lookups} scope-table lookups by name (${lookups / 10_000} a call): the site does not keep its not-a-def / not-bound answer'
}

// A site whose record says "no def, not bound" (a builtin call) goes to
// exec_call_bfn straight: call_d_closure's checks (the capture, the bindings,
// the tail and stack tests, the resolution) all end in a bail there for such
// a site, and exec_call_bfn makes its own (cx-core-code#384).
fn test_a_builtin_call_site_skips_the_def_call_checks() {
	if compiled_off_skip(@FN) {
		return
	}
	cbs_run(10)
	g_cdr_probe = true
	c0 := g_cdr_closure
	g_cdr_probe = false
	got, _, bfn := cbs_run(10_000)
	g_cdr_probe = true
	runs := g_cdr_closure - c0
	g_cdr_probe = false
	assert got == '10000', got
	assert bfn >= 9_000, 'only ${bfn} of 10,000 calls were answered by exec_call_bfn'
	assert runs <= 64, '10,000 compiled [\$map-get] calls ran call_d_closure ${runs} times'
}
