module cx

import time

// regex_re2_linear_time_test.v — cx-private#1444 (a): the schema validator's
// `pattern` constraint runs through RE2, which is linear-time by construction,
// so a nested-quantifier pattern on hostile input (ReDoS) answers in time
// proportional to the input. A backtracking engine takes 2^n steps on
// `^(a+)+$` against n a's and a '!' (n = 30 is ~1G steps, seconds in C). This row
// fails, rather than hangs, an engine swap that loses the guarantee: the
// small input is short enough for a backtracking engine to finish slowly.

fn hostile(n int) string {
	return 'a'.repeat(n) + '!'
}

fn test_nested_quantifier_pattern_answers_without_backtracking() {
	pattern := '^(a+)+$'
	// warm the compile cache so the timings below are the match alone
	assert re2_full_match(pattern, 'aaa')
	mut sw := time.new_stopwatch()
	assert !re2_full_match(pattern, hostile(30))
	small_us := sw.elapsed().microseconds()
	// a backtracking engine needs ~2^30 = 1G steps here (seconds);
	// RE2 answers in microseconds
	assert small_us < 100_000, 'n=30 took ${small_us} us: the engine backtracks'
	sw = time.new_stopwatch()
	assert !re2_full_match(pattern, hostile(100_000))
	large_us := sw.elapsed().microseconds()
	// linear: 100k characters in well under a second on any box this suite runs on
	assert large_us < 1_000_000, 'n=100000 took ${large_us} us'
	assert re2_full_match(pattern, 'a'.repeat(100_000))
}
