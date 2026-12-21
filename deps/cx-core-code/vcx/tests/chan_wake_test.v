module main

import os
import time
import testenv

// chan_wake_test.v — cx-core-code#130.
//
// A blocked channel op polled its condition every millisecond, so every
// rendezvous hand-off cost about a millisecond a hop: Go's doubleselect (one
// sender choosing among four rendezvous channels with a send [?select], four
// workers forwarding into one shared channel, the main thread receiving) took
// 1.6 ms a value — 160 s for the program's 100,000 values where Python
// threads take 9 s. A blocked op now sleeps on a parker registered on its
// channel(s) and every channel change wakes it.
//
// The rows: the hand-off is not polled (with the timed re-check stretched
// to a second, 1,000 values in a tenth of what polling needs); the main
// thread's deadlock floor does not end a wait while a woken worker has not
// run yet (every value arrives, run after run — the
// first cut lost values at N=1000 under load); and a parker's timed sleep
// never wedges (the fork's Semaphore.timed_wait spins for ever on the 1 in
// 1,000,000 deadline whose nanoseconds land on 1e9 — sixteen blocked workers
// for a second make ~16,000 timed sleeps).
//
// cx-core-code#132: the main thread's wait ends only on a proven deadlock —
// every live worker parked and no parked wait able to end — not after 50 ms
// of all-parked wall clock. The row: the only worker waits in a [?select]
// whose timeout case fires at 200 ms; the floor answered the main receive
// CXER0202 at 50 ms, the proof waits for [late].

fn doubleselect(n int) string {
	return '[?let [= \$n ${n}]
      [= \$cs [?to-sequence [?for [in \$k [\$range 1 4]] [yield [?channel name="ds130" buffer=0]]]]]
      [= \$done [?channel name="ds130done" buffer=0]]
      [= \$out [?channel name="ds130out" buffer=0]]
      [= \$s [?worker name="ds130send" [body
              [?loop [= \$i 1]
                [?if [> \$i \$n]
                  [then [break ([?close [\$nth \$cs 1]], [?close [\$nth \$cs 2]], [?close [\$nth \$cs 3]], [?close [\$nth \$cs 4]])]]
                  [else [?let [= \$t [?select [case [to [\$nth \$cs 1] \$i] [ok]] [case [to [\$nth \$cs 2] \$i] [ok]]
                                             [case [to [\$nth \$cs 3] \$i] [ok]] [case [to [\$nth \$cs 4] \$i] [ok]]]]
                          [continue [+ \$i 1]]]]]]]]]
      [= \$ms [?to-sequence [?for [in \$k [\$range 1 4]] [yield [?worker name="ds130mux" [body
              [?loop
                [?let [= \$v [?receive from=[\$nth \$cs \$k]]]
                  [?match \$v
                    [case [err] [break [?send true to=\$done]]]
                    [else [?let [= \$t [?send \$v to=\$out]] [continue]]]]]]]]]]]]
      [= \$closer [?worker name="ds130close" [body [?let [= \$all [?to-sequence [?for [in \$_ [\$range 1 4]] [yield [?receive from=\$done]]]]] [?close \$out]]]]]
  [?loop [= \$count 0] [= \$sum 0]
    [?let [= \$v [?receive from=\$out]]
      [?match \$v
        [case [err] [break (\$count, \$sum, \$v@code)]]
        [else [continue [+ \$count 1] [+ \$sum \$v]]]]]]]
'
}

fn write_prog(label string, src string) string {
	path := os.join_path(os.temp_dir(), 'cx_chan_wake_${label}_${os.getpid()}.cx')
	os.write_file(path, src) or { panic(err) }
	return path
}

fn want(n int) string {
	return "(${n}, ${i64(n) * (n + 1) / 2}, 'cx-err:CXER0200')"
}

// The hand-off is woken, not polled. CX_CHAN_POLL_MS stretches the timed
// re-check of a blocked op that has no posted wake to rely on (the main
// thread's receive here); a worker wait that every ending posts already
// sleeps 60 s between re-checks (cx-core-code#116). So an op that waits for
// its re-check instead of a wake costs 10 s (main) or 60 s (a worker) a
// value. Woken, a value costs a few wake-to-run latencies: 1,000 values took
// ~0.25 s quiet, ~21-25 s with the box crushed (120 powserx loops beside it,
// 0 % idle), and ~100 s for 1,000 at load ~400 (priv's post-merge suite,
// 3:26 for the old 2,000-value row) — at 1,000 values x 1 s the old bound
// (a tenth of a 1,000 s polled floor) had no headroom left there. Stretching
// the re-check instead of the value count keeps the polled floor far above
// any load: 100 values x 10 s = 1,000 s polled, bound a tenth of it (100 s),
// woken ~10 s at load ~400 and ~2.5 s crushed. A hand-off that waits for
// its re-check one time in ten still fails it.
fn test_doubleselect_hand_off_is_not_polled() {
	n := 100
	poll_ms := 10000
	bound := time.Duration(i64(n) * poll_ms * time.millisecond / 10)
	path := write_prog('100poll', doubleselect(n))
	defer {
		os.rm(path) or {}
	}
	sw := time.new_stopwatch()
	r := os.execute("CX_CHAN_POLL_MS=${poll_ms} perl -e 'alarm ${int(bound.seconds()) * 2}; exec @ARGV' ${testenv.cx_bin()} ${path}")
	el := sw.elapsed()
	assert r.exit_code == 0 && r.output.trim_space() == want(n), 'doubleselect ${n} (CX_CHAN_POLL_MS=${poll_ms}): exit ${r.exit_code}: ${r.output.trim_space()#[..160]}'
	assert el < bound, 'doubleselect ${n} with a ${poll_ms} ms timed re-check took ${el} (bound ${bound}; a polled hand-off costs ${poll_ms / 1000} s a value at the main thread, 60 s at a worker): a blocked op waited for its re-check, not a wake (cx-core-code#130)'
}

// Every value arrives on every run: the main receive's deadlock floor never
// fires while a worker a channel change woke has not been scheduled yet.
fn test_doubleselect_1000_every_value_twenty_times() {
	path := write_prog('1k', doubleselect(1000))
	defer {
		os.rm(path) or {}
	}
	mut bad := []string{}
	for i in 0 .. 20 {
		r := os.execute('${testenv.cx_bin()} ${path}')
		if r.exit_code != 0 || r.output.trim_space() != want(1000) {
			bad << 'run ${i + 1}: exit ${r.exit_code}: ${r.output.trim_space()#[..160]}'
		}
	}
	assert bad.len == 0, 'doubleselect 1000: ${bad.len}/20 runs lost values (cx-core-code#130) —\n${bad.join('\n')}'
}

// Sixteen workers blocked on a channel nobody serves for a second, then
// cancelled: ~16,000 timed parker sleeps, each of which must end.
fn test_blocked_workers_sleep_and_cancel() {
	path := write_prog('sleep', '[?let [= \$d [?channel name="d130" buffer=0]]
      [= \$ws [?to-sequence [?for [in \$k [\$range 1 16]] [yield [?worker name="w130" [body [?receive from=\$d]]]]]]]
      [= \$z [?sleep 1s]]
      [= \$ks [?to-sequence [?for [in \$w \$ws] [yield [?cancel worker=\$w]]]]]
  [\$count \$ks]]
')
	defer {
		os.rm(path) or {}
	}
	r := os.execute("perl -e 'alarm 60; exec @ARGV' ${testenv.cx_bin()} --allow-clock ${path}")
	assert r.exit_code == 0 && r.output.trim_space() == '16', 'sixteen blocked workers: exit ${r.exit_code}: ${r.output.trim_space()#[..160]}'
}

// cx-core-code#116: a worker wait that every ending posts sleeps 60 s
// between timed re-checks (chan_park_cap), so a [?cancel] must post it. The
// main receive after the cancel ends only once the cancelled worker has
// observed it and exited (the deadlock proof counts a cancelled wait as able
// to end): ~0.3 s woken; without the post, the worker's next timed re-check
// 60 s later.
fn test_cancel_wakes_a_parked_worker() {
	path := write_prog('cancel116', '[?let [= \$d [?channel name="d116" buffer=0]]
      [= \$w [?worker name="w116" [body [?receive from=\$d]]]]
      [= \$z [?sleep 300ms]]
      [= \$k [?cancel worker=\$w]]
  [?receive from=\$d]@code]
')
	defer {
		os.rm(path) or {}
	}
	sw := time.new_stopwatch()
	r := os.execute("perl -e 'alarm 120; exec @ARGV' ${testenv.cx_bin()} --allow-clock ${path}")
	took := sw.elapsed()
	assert r.exit_code == 0 && r.output.trim_space() == "'cx-err:CXER0202'", 'cancel of a parked worker: exit ${r.exit_code}: ${r.output.trim_space()#[..160]}'
	assert took < 30 * time.second, 'cancel of a parked worker took ${took}: the cancel did not post its wait (cx-core-code#116), it waited for the 60 s re-check'
}

// cx-core-code#116: a chain of 4,000 relay workers, each parked on a
// rendezvous receive until the value reaches it. Each parked worker woke on
// a timer (every 50 ms, then on a 1 ms -> 2 s ramp) and the kernel time of
// those wakes grew faster than the worker count: 4,000 did not finish in
// 100 s (2,525 s of system time); with posted waits sleeping 60 s it takes
// ~1.3 s quiet, ~7 s at load 744.
fn test_chain_of_4000_parked_workers() {
	path := write_prog('chain116', '[?def relay impure (\$l \$r) [?send [?receive from=\$r] to=\$l]]
[?wait-for worker=[?worker name="m" [body
  [?let [= \$left [?channel name="L" buffer=0]]
        [= \$right [?reduce [\$range 1 4000]
                    [using [?fn (\$l \$i)
                      [?let [= \$r [?channel name=[?str "c{\$i}"] buffer=0]]
                            [= \$w [?worker name=[?str "relay{\$i}"] [body [\$relay \$l \$r]]]]
                        \$r]]]
                    [init \$left]]]
        [= \$f [?worker name="first" [body [?send 1 to=\$right]]]]
    [?receive from=\$left]]]]]
')
	defer {
		os.rm(path) or {}
	}
	r := os.execute("perl -e 'alarm 90; exec @ARGV' ${testenv.cx_bin()} ${path}")
	assert r.exit_code == 0 && r.output.trim_space() == '1', 'chain of 4,000 workers: exit ${r.exit_code} (142 = the 90 s alarm): ${r.output.trim_space()#[..160]}'
}

fn test_main_receive_waits_for_a_select_that_can_time_out() {
	path := write_prog('selto', '[?let [= \$c [?channel name="c132" buffer=0]] [= \$d [?channel name="d132" buffer=0]] [= \$w [?worker name="w132" [body [?let [= \$t [?select [case [from \$d \$m] [got \$m]] [case [timeout 200ms] [late]]]] [?send \$t to=\$c]]]]] [?receive from=\$c]]\n')
	defer {
		os.rm(path) or {}
	}
	for i in 0 .. 5 {
		r := os.execute('${testenv.cx_bin()} ${path}')
		assert r.exit_code == 0 && r.output.trim_space() == '[late]', 'run ${i + 1}: the main receive did not wait for the worker whose select times out (cx-core-code#132): exit ${r.exit_code}: ${r.output.trim_space()#[..160]}'
	}
}

// cx-core-code#134: a main-thread op whose last live worker closes the
// channel and exits answers as the close says, never as if no worker had
// been there. [?send]: the wait ended on "no live worker" and left the value
// queued on the closed channel, answering [ok] — every run (the worker closes
// while the send is parked). [?receive] / [?select]: the closer's close and
// exit landing between the op's closed check and its live-worker check
// answered RECV_TIMEOUT (doubleselect: 3 runs in 2,400 under contention); the
// rows run 20,000 rounds per process, eight processes at once (the old code
// missed in 12 of 32 such runs for receive and 26 times in 16 for select).
fn last_close_prog(op string) string {
	return '[?reduce [\$range 1 20000] [using [?fn (\$acc \$i) [?let [= \$c [?channel name=[?str "c134{\$i}"] buffer=0]] [= \$w [?worker name="w134" [body [?let [= \$z [?reduce [\$range 0 [% \$i 97]] [using [?fn (\$a \$j) [+ \$a \$j]]] [init 0]]] [?close \$c]]]]] [= \$v ${op}] [?if [= \$v@code "cx-err:CXER0200"] [then \$acc] [else [+ \$acc 1]]]]]] [init 0]]\n'
}

fn test_main_send_sees_the_last_workers_close() {
	path := write_prog('lastsend', '[?let [= \$c [?channel name="c134" buffer=0]] [= \$w [?worker name="w134" [body [?let [= \$z [?reduce [\$range 0 50] [using [?fn (\$a \$j) [+ \$a \$j]]] [init 0]]] [?close \$c]]]]] [= \$v [?send 1 to=\$c]] \$v@code]\n')
	defer {
		os.rm(path) or {}
	}
	for i in 0 .. 5 {
		r := os.execute('${testenv.cx_bin()} ${path}')
		assert r.exit_code == 0 && r.output.trim_space() == "'cx-err:CXER0200'", 'run ${i + 1}: a main [?send] whose only worker closed the channel and exited answered ${r.output.trim_space()#[..160]} (exit ${r.exit_code}), not CHANNEL_CLOSED (cx-core-code#134)'
	}
}

fn test_main_receive_and_select_see_the_last_workers_close() {
	for op in ['[?receive from=\$c]', '[?select [case [from \$c \$m] \$m]]'] {
		path := write_prog('lastclose', last_close_prog(op))
		mut ps := []&os.Process{}
		for _ in 0 .. 8 {
			mut p := os.new_process(testenv.cx_bin())
			p.set_args([path])
			p.set_redirect_stdio()
			p.run()
			ps << p
		}
		mut bad := []string{}
		for mut p in ps {
			out := p.stdout_slurp().trim_space()
			p.wait()
			if p.code != 0 || out != '0' {
				bad << 'exit ${p.code}: ${out#[..120]}'
			}
			p.close()
		}
		os.rm(path) or {}
		assert bad.len == 0, '${op}: ${bad.len}/8 processes answered something other than CHANNEL_CLOSED after the last worker closed and exited, in some of 20,000 rounds (cx-core-code#134): ${bad.join('; ')}'
	}
}
