module main

import os
import testenv

// chan_handoff_storm_test.v — cx-core-code#133: a rendezvous send hands its
// value to a parked committed [?receive] and answers at once (ch_handoff), so
// the value must reach exactly one receiver however the receivers race: a
// fast-path receive taking it first, a receiver leaving on the close with a
// value its count held. Two storms, twenty runs each:
// - select: a worker's four-case select send spreads 1..20000 over four
//   rendezvous channels, four workers forward theirs into one rendezvous
//   channel the main thread receives from (doubleselect's shape); every value
//   arrives once (count and sum);
// - close: the main thread sends 1..2000 on one rendezvous channel to eight
//   receiving workers, then closes it; each worker reports what it took once
//   it reads CHANNEL_CLOSED: together, every value once.

const select_storm = '[?def sender impure (\$n \$c1 \$c2 \$c3 \$c4)
  [?loop [= \$i 1]
    [?if [> \$i \$n]
      [then [break ([?close \$c1], [?close \$c2], [?close \$c3], [?close \$c4])]]
      [else [?let [= \$s [?select [case [to \$c1 \$i] [ok]] [case [to \$c2 \$i] [ok]] [case [to \$c3 \$i] [ok]] [case [to \$c4 \$i] [ok]]]]
              [continue [+ \$i 1]]]]]]]
[?def mux impure (\$out \$in \$done)
  [?loop [?let [= \$v [?receive from=\$in]]
    [?match \$v [case [err] [break [?send true to=\$done]]] [else [?let [= \$s [?send \$v to=\$out]] [continue]]]]]]]
[?let [= \$n 20000]
      [= \$cs [?to-sequence [?for [in \$k [\$range 1 4]] [yield [?channel name="c" buffer=0]]]]]
      [= \$done [?channel name="done" buffer=0]]
      [= \$out [?channel name="out" buffer=0]]
      [= \$s [?worker name="sender" [body [\$sender \$n [\$nth \$cs 1] [\$nth \$cs 2] [\$nth \$cs 3] [\$nth \$cs 4]]]]]
      [= \$ms [?to-sequence [?for [in \$k [\$range 1 4]] [yield [?worker name="mux" [body [\$mux \$out [\$nth \$cs \$k] \$done]]]]]]]
      [= \$closer [?worker name="closer" [body [?let [= \$all [?to-sequence [?for [in \$_ [\$range 1 4]] [yield [?receive from=\$done]]]]] [?close \$out]]]]]
  [?loop [= \$got 0] [= \$sum 0]
    [?let [= \$v [?receive from=\$out]]
      [?match \$v [case [err] [break (\$got, \$sum)]] [else [continue [+ \$got 1] [+ \$sum \$v]]]]]]]
'

const close_storm = '[?let [= \$n 2000]
      [= \$c [?channel name="h" buffer=0]]
      [= \$r [?channel name="r" buffer=0]]
      [= \$ws [?to-sequence [?for [in \$k [\$range 1 8]] [yield [?worker name="w" [body
        [?loop [= \$got 0] [= \$sum 0]
          [?let [= \$v [?receive from=\$c]]
            [?match \$v [case [err] [break [?send (\$got, \$sum) to=\$r]]] [else [continue [+ \$got 1] [+ \$sum \$v]]]]]]]]]]]]
      [= \$sent [?reduce [\$range 1 \$n] [using [?fn (\$a \$i) [?let [= \$z [?send \$i to=\$c]] [+ \$a 1]]]] [init 0]]]
      [= \$x [?close \$c]]
      [= \$rs [?to-sequence [?for [in \$_ [\$range 1 8]] [yield [?receive from=\$r]]]]]
  (\$sent, [\$sum [?for [in \$x \$rs] [yield [\$nth \$x 1]]]], [\$sum [?for [in \$x \$rs] [yield [\$nth \$x 2]]]])]
'

fn storm(name string, src string, want string) {
	path := os.join_path(os.temp_dir(), 'cx_handoff_${name}_${os.getpid()}.cx')
	os.write_file(path, src) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	mut bad := []string{}
	for i in 0 .. 20 {
		r := os.execute("perl -e 'alarm 120; exec @ARGV' ${testenv.cx_bin()} ${path}")
		if r.exit_code != 0 || r.output.trim_space() != want {
			bad << 'run ${i + 1}: exit ${r.exit_code} (142 = the 120 s alarm): ${r.output.trim_space()#[..200]}'
		}
	}
	assert bad.len == 0, 'the ${name} hand-off storm: ${bad.len}/20 runs did not answer ${want} (cx-core-code#133) —\n${bad.join('\n')}'
}

fn test_a_select_send_handoff_storm_delivers_every_value_once() {
	storm('select', select_storm, '(20000, 200010000)')
}

fn test_a_close_racing_handed_values_delivers_every_value_once() {
	storm('close', close_storm, '(2000, 2000, 2001000)')
}
