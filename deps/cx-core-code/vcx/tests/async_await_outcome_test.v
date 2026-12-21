module main

import os
import testenv

// async_await_outcome_test.v — cx-core-code#229.
//
// An awaiter read a future's state without the futures lock its body's thread
// publishes state, value and cause under, so on another core it could see
// `done` before the value: the case program-core200-await-all-drains-a-generator
// read `((4623846208, 4), (3, 4))` once in a gate (a torn node, the new int kind
// over the record's initial element payload), and this stress read `((), 4)`
// once in 80,000 await-alls on the release cx before the fix (the initial empty
// node itself), 8 processes at once. The awaiters now read the three together
// under the lock (future_outcome, code.md §10.5.1: a terminal future's value is
// the body's answer).
//
// The row: 8 processes at once, 3 rounds, each awaiting 2,000 generators of two
// futures; every answer must be (2, 4).

const outcome_iterations = 2000

fn outcome_run(path string) string {
	r := os.execute('${testenv.cx_bin()} ${path}')
	if r.exit_code != 0 {
		return 'exit ${r.exit_code}: ${r.output.trim_space()#[..200]}'
	}
	want := '[out ' + []string{len: outcome_iterations, init: '(2, 4)'}.join(' ') + ']'
	got := r.output.trim_space()
	if got != want {
		mut odd := []string{}
		for part in got.trim_string_left('[out ').trim_string_right(']').split(') (') {
			p := part.trim('()')
			if p != '2, 4' {
				odd << '(${p})'
			}
		}
		return '${odd.len} wrong answer(s): ${odd#[..5].join(' ')}'
	}
	return ''
}

fn test_await_all_over_a_generator_reads_every_value_under_load() {
	path := os.join_path(os.temp_dir(), 'cx_await_outcome_${os.getpid()}.cx')
	os.write_file(path, '[out [?for [in \$k [\$range 1 ${outcome_iterations}]] [yield [?await-all [?for [in \$i (1, 2)] [yield [?async [* \$i 2]]]]]]]]\n') or {
		panic(err)
	}
	defer {
		os.rm(path) or {}
	}
	mut bad := []string{}
	for round in 1 .. 4 {
		mut ths := []thread string{}
		for _ in 0 .. 8 {
			ths << spawn outcome_run(path)
		}
		for i, msg in ths.wait() {
			if msg != '' {
				bad << 'round ${round} process ${i + 1}: ${msg}'
			}
		}
	}
	assert bad.len == 0, '[?await-all] read a future before its value (cx-core-code#229):\n${bad.join('\n')}'
}
