module code

// col_stat_args_462_test.v — https://github.com/cx-home/cx-core-code/issues/462:
// [$median], [$stddev] and [$percentile] (builtin_col_stat, cx-core-code#259)
// read args[0] (args[1] for percentile) before any count check, and
// dispatch_call_fallback's one argument-count check (cx-core-code#415) covers a
// name only when builtin_min_args gives it a floor — these three had none, so
// a call with too few arguments, or the bare word as data ([x [a median]]),
// ended the process with a V panic (array.get: index out of range).
//
//   a — a call below the floor answers CXER0100 naming the builtin and its count.
//   b — the bare word as data answers the same err as the call with no argument.
//   c — every name invoke_builtin has an arm for (builtin_route_core_names),
//       called with no argument and as a bare word, answers: none panics. The
//       #415 sweep (vcx/tests/builtin_min_args_sweep_test.v) reads hyphenated
//       names only, which is how these three were missed.

fn cs462_eval(prog string) string {
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn test_462_a_col_stat_call_below_its_floor_answers_cxer0100() {
	for prog, want in {
		r'[$median]':         'median: expected at least 1 argument(s), got 0'
		r'[$stddev]':         'stddev: expected at least 1 argument(s), got 0'
		r'[$percentile]':     'percentile: expected at least 2 argument(s), got 0'
		r'[$percentile 0.5]': 'percentile: expected at least 2 argument(s), got 1'
	} {
		got := cs462_eval(prog)
		assert got.contains('CXER0100') && got.contains(want), '${prog} answered ${got}'
	}
	// the calls the floors leave alone still answer
	for prog in [r'[$median (3, 1, 2)]', r'[$stddev (1, 2, 3)]', r'[$percentile 0.5 (1, 2, 3)]'] {
		got := cs462_eval(prog)
		assert !got.contains('CXER') && !got.starts_with('ERR'), '${prog} answered ${got}'
	}
}

fn test_462_the_bare_word_as_data_answers_the_calls_err() {
	for w in ['median', 'stddev', 'percentile'] {
		got := cs462_eval('[x [a ${w}]]')
		assert got.contains('CXER0100') && got.contains('${w}: expected at least'), '[x [a ${w}]] answered ${got}'
	}
}

fn test_462_no_core_builtin_called_with_no_argument_panics() {
	for n in builtin_route_core_names {
		// a panic ends the process here; the last line names the call
		eprintln('[462 sweep] ${n}')
		_ := cs462_eval('[\$${n}]')
		_ := cs462_eval('[x [a ${n}]]')
	}
	eprintln('[462 sweep] ${builtin_route_core_names.len} names answered')
}
