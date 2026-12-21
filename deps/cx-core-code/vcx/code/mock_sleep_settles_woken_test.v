@[has_globals]
module code

import cx
import time

// mock_sleep_settles_woken_test.v — cx-core-code#294: conformance case
// program-timeout-012b answered CXER0202 under load (two loaded landing gates
// on box-2 in 7 days). A [?timeout] body spawns
// [?async [?sleep 500ms mock] [?send "late-in-async" to=$ch]] and is cancelled
// at 100 ms; the program then runs [?sleep 1s mock] and
// [?try-receive from=$ch timeout=10ms]. The main thread's mock sleep moved the
// clock past the future's wake and returned at once, so whether the send had
// landed depended on the future's thread getting a turn inside the receive's
// 10 ms (the parked future polls the clock each millisecond) — scheduling, not
// the program (code.md §10.5.1: the fire-and-forget future runs to its
// terminal, so its send lands once the clock reaches its wake). A mock sleep
// that moves the clock past a parked future's wake now lets that future run
// until it settles: terminal, parked again, told to stop, or asleep in a
// blocked channel op. g_park_wake_hold_ns holds a woken future off, as load does.

const ms294_prog = '[?let [= \$ch [?channel name="timeout-012b" buffer=4]]
      [= \$r [?timeout 100ms [?let [= \$f [?async [?let [= \$_ [?sleep 500ms mock]] [= \$_ [?send "late-in-async" to=\$ch]] done]]]
                                  [= \$v [?await \$f]]
                                  \$v]]]
      [= \$_z [?sleep 1s mock]]
      [= \$a [?try-receive from=\$ch timeout=10ms]]
  ([?match \$r [case [err @code=\$x] [\$string \$x]] [else [completed value=\$r]]],
   [?match \$a [case [err @code=\$x] [\$string \$x]] [else [landed value=\$a]]])]'

fn ms294_run(src string) string {
	prog := cx.parse_program(src) or { return 'PARSE-THREW: ${err.msg()}' }
	mut env := new_env()
	r := eval(prog.body, mut env) or { return 'THREW: ${err.msg()}' }
	return render_canonical(force_lazy_result(r, mut env))
}

fn test_a_held_off_woken_future_sends_before_the_mock_sleep_returns() {
	g_park_wake_hold_ns = i64(200 * time.millisecond)
	defer {
		g_park_wake_hold_ns = 0
	}
	got := ms294_run(ms294_prog)
	assert got.contains('cx-err:CXER0141'), got
	assert got.contains('landed value=late-in-async'), got
}

fn test_the_case_answers_as_written_with_no_hold() {
	got := ms294_run(ms294_prog)
	assert got.contains('cx-err:CXER0141'), got
	assert got.contains('landed value=late-in-async'), got
}

fn test_woken_by_names_only_live_sleepers_the_move_passes() {
	mut env := new_env()
	mut s := env.state
	s.futures['due'] = &FutureRecord{ state: 'running', concurrent: true, parked_until_ns: 500 }
	s.futures['later'] = &FutureRecord{ state: 'running', concurrent: true, parked_until_ns: 5_000 }
	s.futures['told'] = &FutureRecord{ state: 'running', concurrent: true, parked_until_ns: 500, cancel_requested: true }
	s.futures['done'] = &FutureRecord{ state: 'done', concurrent: true, parked_until_ns: 500 }
	s.futures['lazy'] = &FutureRecord{ state: 'pending', parked_until_ns: 500 }
	s.futures['running'] = &FutureRecord{ state: 'running', concurrent: true }
	w := s.futures_woken_by(1_000)
	assert w.len == 1
	assert voidptr(w[0]) == voidptr(s.futures['due'])
}

fn test_settled_waits_for_a_woken_future_until_it_ends_parks_again_or_blocks() {
	mut env := new_env()
	mut s := env.state
	mut f := &FutureRecord{ state: 'running', concurrent: true, parked_until_ns: 500 }
	s.futures['f'] = f
	fs := [f]
	assert !s.futures_settled(fs, 1_000) // still parked at its old wake: not yet run
	f.parked_until_ns = 0
	assert !s.futures_settled(fs, 1_000) // running
	f.parked_until_ns = 1_600
	assert s.futures_settled(fs, 1_000) // parked again past the clock
	f.parked_until_ns = 0
	f.chan_waiting = true
	assert s.futures_settled(fs, 1_000) // asleep in a blocked channel op
	f.chan_waiting = false
	f.state = 'done'
	assert s.futures_settled(fs, 1_000)
}
