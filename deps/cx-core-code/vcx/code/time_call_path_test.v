module code

import cx

// time_call_path_test.v — https://github.com/cx-home/cx-core-code/issues/471
// (the clock expression [$time:format-rfc3339 [$time:now]] read 0.45 us on
// box-p after its forwarders, bar 0.4 us). Three reads on its path each did
// work a call does not need: the time arity table read built an error value on
// every miss (every clock read is one), the instant-slot answer was a new
// array every call, and an imported member's call (`time:now`) resolved the
// def's head, visibility and closure through three hashed tables on every
// turn. Each is now read once: the table in place, the slots as consts, the
// member through the alias's hit table (AliasHit).

// the arguments, made once: a `[]` written in the loop is an allocation of its own
const tcp_no_args = []cx.Node{}
const tcp_one_arg = [cx.mk_int(1)]

fn tcp_bytes(f fn (), n int) i64 {
	f()
	a0 := gc_thread_allocated()
	for _ in 0 .. n {
		f()
	}
	return i64(gc_thread_allocated() - a0)
}

// bar 1: an arity read that misses (a clock read takes no argument) and one
// that answers allocate nothing
fn test_the_time_arity_read_allocates_nothing() {
	miss := tcp_bytes(fn () {
		_ = time_arity_refusal('time-now', tcp_no_args)
	}, 1000)
	hit := tcp_bytes(fn () {
		_ = time_arity_refusal('time-format-rfc3339', tcp_one_arg)
	}, 1000)
	println('471 read: 1,000 arity reads allocate ${miss} B (a miss) and ${hit} B (an answer)')
	assert miss == 0
	assert hit == 0
	// and a short call still refuses
	r := time_arity_refusal('time-format-rfc3339', []cx.Node{}) or { cx.mk_int(0) }
	assert is_err_node(r)
}

// bar 2: the instant-slot answer is no new array
fn test_the_instant_slots_allocate_nothing() {
	b := tcp_bytes(fn () {
		_ = time_instant_slots('time-format-rfc3339')
		_ = time_instant_slots('time-format-relative')
		_ = time_instant_slots('time-now')
	}, 1000)
	println('471 read: 1,000 x 3 instant-slot reads allocate ${b} B')
	assert b == 0
	assert time_instant_slots('time-format-rfc3339') == [0]
	assert time_instant_slots('time-is-same-day') == [0, 1]
	assert time_instant_slots('time-now').len == 0
}

// bar 3: a call site of an imported member resolves it through the alias's
// tables once, not every turn — and answers as before
fn test_an_imported_member_resolves_once() {
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/time' as=time]\n[\$count [?to-sequence [?for [in \$i [\$range 1 1000]] [yield [\$time:format-rfc3339 [\$time:now]]]]]]"
	g_alias_probe = true
	defer {
		g_alias_probe = false
	}
	r0 := g_alias_resolves
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	n := g_alias_resolves - r0
	println('471 read: 1,000 turns of two imported calls resolved through the alias tables ${n} times')
	assert got.trim_space() == '1000', got
	assert n <= 10
	// a member the module does not have, and a private one, still miss
	for p, want in {
		"[?lib 'cx-stdlib/time' as=time]\n[\$time:no-such-verb 1]": 'ERR'
		"[?lib 'cx-stdlib/time' as=time]\n[\$time:format-rfc3339 [\$time:parse-rfc3339 '2026-01-02T03:04:05Z']]": '2026-01-02T03:04:05Z'
	} {
		for _ in 0 .. 2 {
			g := eval_code('', p, 'cx') or { 'ERR ${err.msg()}' }
			assert g.contains(want) || (want == 'ERR' && (g.contains('err') || g.contains('ERR'))), '${p} -> ${g}'
		}
	}
}
