module main

import os
import testenv

// walker_let_scrub_memory_test.v — https://github.com/cx-home/cx-private/issues/2052
// (reverse-complement's peak): an impure def runs on the walker, and a [?let] binding of
// its body that makes and drops a large value — reverse-complement's chunk recursion binds
// the string of [$bytes:to-string-utf8 [$io:read-bytes $in $size]], the 3 MiB read image
// dropped — kept that value marked through every deeper level of the recursion: a stale word
// of the dead stack under eval_let's frame named it, and the conservative stack scan marked
// it (box-2, core 387ca3898: 64 levels of a 1 MiB chunk 211 MB resident, interpreted and
// native alike; the same def declared pure, on the compiled tree's let_scrub, 11 MB).
// A walker binding now scrubs the dead stack under its frame as the compiled tree's lheavy
// binding does (walk_let_heavy, let_base_push / let_scrub).
// The guard reads what the collector marks (VGC_GCTRACE=1, the largest marked= over the
// run): each of 64 levels binds the length of a fresh 1 MiB string it drops, against one
// level — and again with each level's recursive call bound by a [?let] of its own, as
// reverse-complement's letters binds [= $r [$letters …]]: every level's binding stays open,
// so past the 32 open bindings let_base_push keeps a baseline for no level scrubbed (26 MB
// interpreted, 34 MB native over one level on 1935a0a3d). The positive control keeps each level's string bound and read after the recursion
// returns, so it is live at every level: it must read 48 MB or more over one level.

const prog = '[?def depth impure (\$size \$lim \$t \$k) [?let [= \$n [?if [> \$k \$lim] [then 0] [else [\$str-length [\$str-repeat "a" \$size]]]]] [?if [= \$n 0] [then [?str "{\$t} {\$k}"]] [else [\$concat [\$depth \$size \$lim [+ \$t \$n] [+ \$k 1]] \'\']]]]] [?def kept impure (\$size \$lim \$t \$k) [?let [= \$s [?if [> \$k \$lim] [then \'\'] [else [\$str-repeat "a" \$size]]]] [= \$n [\$str-length \$s]] [?if [= \$n 0] [then [?str "{\$t} {\$k}"]] [else [\$concat [\$kept \$size \$lim [+ \$t \$n] [+ \$k 1]] [?if [= [\$str-length \$s] -1] [then \'x\'] [else \'\']]]]]]] [?def deepr impure (\$size \$lim \$t \$k) [?let [= \$n [?if [> \$k \$lim] [then 0] [else [\$str-length [\$str-repeat "a" \$size]]]]] [?if [= \$n 0] [then [?str "{\$t} {\$k}"]] [else [?let [= \$r [\$deepr \$size \$lim [+ \$t \$n] [+ \$k 1]]] [\$concat \$r \'\']]]]]] '

// most_marked runs CALL with VGC_GCTRACE=1 under CX_NATIVE=ARM and answers the largest
// marked MB over the run's cycles.
fn most_marked(call string, arm string, tag string, want string) int {
	cx := testenv.cx_bin()
	errf := os.join_path(os.temp_dir(), 'walker_let_scrub_${os.getpid()}_${tag}.txt')
	defer {
		os.rm(errf) or {}
	}
	res := os.execute('CX_NATIVE=${arm} VGC_CM=0 VGC_GCTRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog +
		call)} 2> ${os.quoted_path(errf)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	answer := res.output.trim_space().trim_left("'").trim_right("'")
	assert answer == want, 'unexpected answer for ${tag}: ${res.output}'
	trace := os.read_file(errf) or { panic('no trace: ${err}') }
	mut most := 0
	for line in trace.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		for w in line.split(' ') {
			if w.starts_with('marked=') {
				m := w.all_after('=').trim_right('MB').int()
				if m > most {
					most = m
				}
			}
		}
	}
	return most
}

fn test_a_walker_let_binding_drops_its_temporaries_through_the_recursion() {
	for arm in ['0', '1'] {
		one := most_marked('[\$depth 1048576 0 0 0]', arm, 'one${arm}', '1048576 1')
		deep := most_marked('[\$depth 1048576 63 0 0]', arm, 'deep${arm}', '67108864 64')
		kept := most_marked('[\$kept 1048576 63 0 0]', arm, 'kept${arm}', '67108864 64')
		deepr := most_marked('[\$deepr 1048576 63 0 0]', arm, 'deepr${arm}', '67108864 64')
		eprintln('walker_let_scrub CX_NATIVE=${arm}: one level ${one} MB, 64 levels ${deep} MB, 64 bound ${deepr} MB, 64 kept ${kept} MB')
		assert kept >= one + 48, 'control CX_NATIVE=${arm}: 64 levels each keeping its 1 MiB string marked only ${kept} MB against ${one} MB for one level — the measure does not see a retained value'
		assert deep <= one + 16, 'CX_NATIVE=${arm}: 64 levels each dropping a 1 MiB string marked ${deep} MB against ${one} MB for one level (kept: ${kept} MB) — a dropped binding temporary stays marked through the recursion'
		assert deepr <= one + 16, 'CX_NATIVE=${arm}: 64 levels each dropping a 1 MiB string, the recursion bound by a binding of its own, marked ${deepr} MB against ${one} MB for one level — past the 32 open bindings a baseline is kept for, no level scrubbed'
	}
}
