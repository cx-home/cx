module code

// forward_time_verbs_test.v — https://github.com/cx-home/cx-core-code/issues/471
// (a record with a formatted clock cost 86,000 instructions a turn). The time
// module's verbs are one-line forwards to their native (`[?def format-rfc3339
// … ($dt::datetime) [$time-format-rfc3339 $dt]]`); each call through the def
// built a frame, bound the parameter and walked the chain to the time arm —
// ~6,700 instructions, more than the format once its text was one buffer. The
// clock-free time verbs are now answered by the native directly, as the set /
// strings / map / array / io forwarders are (forward_native_fast): the same
// native, its arity refusal and its instant reading, the same answer and
// refusal. The def's own path still answers --strict, a labelled or miscounted
// call and an err or lazy-record argument.

fn ftv_eval(prog string, off bool) string {
	g_fwd_native_off = off
	defer {
		g_fwd_native_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn ftv_programs() []string {
	lib := "[?lib 'cx-stdlib/time' as=time]\n"
	return [
		lib + "[\$time:format-rfc3339 [\$time:parse-rfc3339 '2026-12-17T07:50:00.120Z']]",
		lib + "[\$time:format-rfc3339 [\$time:parse-rfc3339 '2026-12-17T07:50:00+05:30']]",
		lib + "[\$time:format-rfc3339 [\$time:datetime 2026 5 26 14 30 0]]",
		lib + "[\$time:format-rfc3339 1765957801123456000]",
		lib + "[\$time:format-rfc3339 'not a datetime']",
		lib + '[\$time:format-rfc3339 [\$time:parse-rfc3339 2026]]',
		lib + "[\$time:format-iso8601 [\$time:parse-datetime '2026-05-26T14:30:00']]",
		lib + "[\$time:format-iso8601 [\$time:date 2026 5 26]]",
		lib + "[\$time:year [\$time:parse-rfc3339 '1999-12-31T23:59:59Z']]",
		lib + "[\$time:add-days [\$time:date 2026 2 27] 3]",
		lib + "[\$time:format-rfc3339 dt=[\$time:datetime 2026 5 26 14 30 0]]",
		lib + "[\$time:format-rfc3339 [\$time:datetime 2026 5 26 14 30 0] 1]",
		lib + "[\$time:format-rfc3339 [\$time:parse-rfc3339 'nope']]",
		lib + "[?for [in \$i [\$range 1 3]] [yield [\$time:format-rfc3339 [\$time:from-unix \$i]]]]",
	]
}

fn test_the_time_verbs_answer_alike_through_the_native_and_through_the_def() {
	caps_set_all()
	effects_trace_disable()
	for i, prog in ftv_programs() {
		via_native := ftv_eval(prog, false)
		via_def := ftv_eval(prog, true)
		assert via_native == via_def, 'program ${i}: the native answers ${via_native}, the def ${via_def}'
	}
}

// bar: a format-rfc3339 a turn is answered by its native, not walked through
// the def
fn test_a_format_per_turn_is_answered_by_the_native() {
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/time' as=time]\n[\$count [?to-sequence [?for [in \$i [\$range 1 1000]] [yield [\$time:format-rfc3339 [\$time:from-unix \$i]]]]]]"
	g_fwd_io_probe = true
	defer {
		g_fwd_io_probe = false
	}
	before := g_fwd_time_answers
	got := ftv_eval(prog, false)
	answered := g_fwd_time_answers - before
	println('471 read: ${answered} of 1,000 format-rfc3339 calls answered by the native')
	assert got.trim_space() == '1000', got
	assert answered >= 1000, '${answered} of 1,000 \$time:format-rfc3339 calls were answered by the native directly'
	before_def := g_fwd_time_answers
	got_def := ftv_eval(prog, true)
	assert got_def == got
	assert g_fwd_time_answers == before_def, 'with the forwarders off a call still took the native path'
}

fn ftv_clock_programs() []string {
	lib := "[?lib 'cx-stdlib/time' as=time]\n"
	return [
		lib + '[> [\$time:year [\$time:now]] 2000]',
		lib + '[\$kind-of [\$time:now]]',
		lib + '[\$kind-of [\$time:today]]',
		lib + '[> [\$time:instant-now] 0]',
		lib + '[\$kind-of [\$time:utc-now]]',
		lib + '[\$time:system-timezone]',
		lib + '[>= [\$time:monotonic-now] 0]',
		lib + '[\$time:now 1]',
		lib + '[?for [in \$i [\$range 1 3]] [yield [\$kind-of [\$time:format-rfc3339 [\$time:now]]]]]',
		lib + '[?def stamp impure () [\$time:format-rfc3339 [\$time:now]]] [\$kind-of [\$stamp]]',
	]
}

// the clock reads (parameterless forwards) answer alike through the native
// and through the def — under a grant of the clock, and refused without it
fn test_the_clock_reads_answer_alike_through_the_native_and_through_the_def() {
	effects_trace_disable()
	for granted in [true, false] {
		for i, prog in ftv_clock_programs() {
			if granted {
				caps_set_all()
			} else {
				caps_set_empty()
			}
			via_native := ftv_eval(prog, false)
			via_def := ftv_eval(prog, true)
			assert via_native == via_def, 'clock program ${i} (granted ${granted}): the native answers ${via_native}, the def ${via_def}'
		}
	}
	caps_set_all()
}

// bar: a [$time:now] a turn is answered by its native, not walked through the
// def
fn test_a_clock_read_per_turn_is_answered_by_the_native() {
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/time' as=time]\n[\$count [?to-sequence [?for [in \$i [\$range 1 1000]] [yield [\$time:now]]]]]"
	g_fwd_io_probe = true
	defer {
		g_fwd_io_probe = false
	}
	before := g_fwd_time_answers
	got := ftv_eval(prog, false)
	answered := g_fwd_time_answers - before
	println('471 read: ${answered} of 1,000 time:now calls answered by the native')
	assert got.trim_space() == '1000', got
	assert answered >= 1000, '${answered} of 1,000 \$time:now calls were answered by the native directly'
}
