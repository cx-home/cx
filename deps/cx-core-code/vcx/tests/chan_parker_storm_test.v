module main

import os
import testenv

// chan_parker_storm_test.v — cx-core-code#133: a thread's channel waits reuse
// one parker (the idle one is kept in its worker record, or the program's for
// the main thread) instead of making and destroying one per wait. A reused
// parker must never carry a wake into the next wait that the wait did not
// earn, nor lose one it did. The storm: eight workers each loop on a [?select]
// of a rendezvous receive and a 1 ms timeout (thousands of waits ended by a
// timeout, the parker going back each time), eight more spin on 2 ms timeouts
// until they are cancelled mid-wait, and the main thread hands 2,000 values to
// the first eight one rendezvous send at a time, then a 0 to each to stop it.
// Every value arrives exactly once (count and sum), every cancel answers, and
// the timeouts fired; twenty runs.

const storm = '[?let [= \$n 2000]
      [= \$c [?channel name="s133" buffer=0]]
      [= \$r [?channel name="r133" buffer=0]]
      [= \$d [?channel name="d133" buffer=0]]
      [= \$ws [?to-sequence [?for [in \$k [\$range 1 8]] [yield [?worker name="w133" [body
        [?loop [= \$got 0] [= \$sum 0] [= \$to 0]
          [?let [= \$v [?select [case [from \$c \$m] \$m] [case [timeout 1ms] -1]]]
            [?if [= \$v 0]
              [then [break [?send (\$got, \$sum, \$to) to=\$r]]]
              [else [?if [= \$v -1]
                [then [continue \$got \$sum [+ \$to 1]]]
                [else [continue [+ \$got 1] [+ \$sum \$v] \$to]]]]]]]]]]]]]
      [= \$idle [?to-sequence [?for [in \$k [\$range 1 8]] [yield [?worker name="i133" [body
        [?loop [= \$t 0] [?let [= \$v [?select [case [from \$d \$m] \$m] [case [timeout 2ms] -1]]] [continue [+ \$t 1]]]]]]]]]]
      [= \$sent [?reduce [\$range 1 \$n] [using [?fn (\$a \$i) [?let [= \$z [?send \$i to=\$c]] [+ \$a 1]]]] [init 0]]]
      [= \$ks [?to-sequence [?for [in \$w \$idle] [yield [?cancel worker=\$w]]]]]
      [= \$stop [?to-sequence [?for [in \$_ [\$range 1 8]] [yield [?send 0 to=\$c]]]]]
      [= \$rs [?to-sequence [?for [in \$_ [\$range 1 8]] [yield [?receive from=\$r]]]]]
  (\$sent, [\$sum [?for [in \$x \$rs] [yield [\$nth \$x 1]]]], [\$sum [?for [in \$x \$rs] [yield [\$nth \$x 2]]]], [\$count \$ks], [> [\$sum [?for [in \$x \$rs] [yield [\$nth \$x 3]]]] 0])]
'

const want = '(2000, 2000, 2001000, 8, true)'

fn test_a_select_timeout_and_cancel_storm_delivers_every_value_once() {
	path := os.join_path(os.temp_dir(), 'cx_chan_storm_${os.getpid()}.cx')
	os.write_file(path, storm) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	mut bad := []string{}
	for i in 0 .. 20 {
		r := os.execute("perl -e 'alarm 120; exec @ARGV' ${testenv.cx_bin()} --allow-clock ${path}")
		if r.exit_code != 0 || r.output.trim_space() != want {
			bad << 'run ${i + 1}: exit ${r.exit_code} (142 = the 120 s alarm): ${r.output.trim_space()#[..200]}'
		}
	}
	assert bad.len == 0, 'the select/timeout/cancel storm: ${bad.len}/20 runs did not answer ${want} (cx-core-code#133) —\n${bad.join('\n')}'
}

// The same storm under the collector forced into its concurrent regime at a
// 1 MB headroom (VGC_CM=1 VGC_HEADROOM_MB=1): a cycle runs every few hundred
// KB, marking while the workers park and wake. A thread's idle parker waits in
// a slot of its worker record, or of the program state for the main thread —
// an object the collector may already have traced (black in a concurrent mark,
// or in the permanent generation, whose dirty spans alone are re-scanned). The
// slot's store is a C compare-and-swap that codegen's write barrier never sees,
// so it calls the barrier itself (chan_parker_slot_barrier); without it a cycle
// swept the idle parker and the thread's next wait took freed memory back:
// a corrupt-lock abort in pthread_mutex_destroy when a worker ended, a SIGBUS
// or SIGSEGV in eval_node (train 20; 12 of these 300 runs on the fix's parent 519742c8,
// 0 of 300 with it). code.md §10.4.1 delivers each value of a group channel to
// exactly one receiver, §10.4.7 answers every select, §10.4.6 every cancel: a
// wait on a freed parker gives none of them. 300 runs, one at a time.
fn test_the_storm_under_a_forced_concurrent_collector_keeps_every_idle_parker() {
	path := os.join_path(os.temp_dir(), 'cx_chan_storm_cm_${os.getpid()}.cx')
	os.write_file(path, storm) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	runs := 300
	mut bad := []string{}
	for i in 0 .. runs {
		r := os.execute("VGC_CM=1 VGC_HEADROOM_MB=1 perl -e 'alarm 120; exec @ARGV' ${testenv.cx_bin()} --allow-clock ${path}")
		if r.exit_code != 0 || r.output.trim_space() != want {
			bad << 'run ${i + 1}: exit ${r.exit_code} (142 = the 120 s alarm): ${r.output.trim_space()#[..200]}'
		}
	}
	assert bad.len == 0, 'the storm under VGC_CM=1 VGC_HEADROOM_MB=1: ${bad.len}/${runs} runs did not answer ${want} (cx-core-code#133, chan_parker_slot_barrier) —\n${bad.join('\n')}'
}
