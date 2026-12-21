module main

import os
import testenv

// set_contains_int_test.v — set.md §3 `contains` (and §2: one key identity,
// the pair (kind, image), type-strict, no numeric widening): an int member's
// membership is read off the set's own store (set_contains_int) in the walker's
// call and in a compiled def's filter alike (gap-269, cx-private#1820: a call
// costs what a builtin call costs, whatever the set's size). Every answer in a
// def is compared with the same call at the top level, and the rows that name
// an answer are checked against it.

fn sc_run(cx string, prog string) (int, string) {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	return res.exit_code, res.output.trim_space()
}

fn sc_no_at(s string) string {
	i := s.index("at='") or { return s }
	k := s[i + 4..].index("'") or { return s }
	return s[..i] + sc_no_at(s[i + 4 + k + 1..])
}

const sc_lib = "[?lib 'cx-stdlib/set' as=set]"

fn test_contains_answers_by_key_identity_in_a_def_and_at_the_top_level() {
	cx := testenv.cx_bin()
	// [set, member, the answer ('' = compare only)]
	cases := [
		['[\$set:of (1, 2, 3)]', '2', 'true'],
		['[\$set:of (1, 2, 3)]', '7', 'false'],
		['[\$set:of (1, 2, 3)]', "'2'", 'false'],
		['[\$set:of (1, 2, 3)]', '2.0e0', 'false'],
		["[\$set:of ('1', 1.5e0, 3)]", '1', 'false'],
		["[\$set:of ('1', 1.5e0, 3)]", '3', 'true'],
		["[\$set:of ('a', 'b')]", '1', 'false'],
		['[\$set:of ()]', '1', 'false'],
		['{1: false, 9: 0}', '9', 'true'],
		['[\$set:of [\$range 1 100]]', '50', 'true'],
		['[\$set:of [\$range 1 100]]', '0', 'false'],
		['[\$set:of [\$range 1 100]]', "'50'", 'false'],
		['[\$set:of [\$range 1 100]]', '-9223372036854775807', 'false'],
		["'not a set'", '1', ''],
		['[\$set:of (1, 2)]', '[a]', ''],
	]
	for cs in cases {
		def_rc, in_def := sc_run(cx, '${sc_lib} [?def c (\$s \$m) [\$set:contains \$s \$m]] [\$c ${cs[0]} ${cs[1]}]')
		top_rc, top := sc_run(cx, '${sc_lib} [\$set:contains ${cs[0]} ${cs[1]}]')
		assert def_rc == top_rc && sc_no_at(in_def) == sc_no_at(top), 'contains ${cs[1]} in ${cs[0]} in a def: rc ${def_rc} ${in_def} against the top level: rc ${top_rc} ${top}'
		if cs[2] != '' {
			assert def_rc == 0 && in_def == cs[2], 'contains ${cs[1]} in ${cs[0]}: ${in_def}'
		}
	}
}

// a compiled def's [where] filter makes the call once per item: after the
// first call resolves it to the set's native (CRun.sok), every later call
// reads the store directly — the count must be the walker's
fn test_contains_filter_in_a_def_counts_what_the_top_level_counts() {
	cx := testenv.cx_bin()
	sets := ['[\$set:of (1, 2, 3)]', '[\$set:of [\$range 5 400 5]]', "[\$set:of ('7', 8.0e0, 9)]",
		'[\$set:of ()]']
	for s in sets {
		for neg in [false, true] {
			w := if neg { '[not [\$set:contains \$s \$i]]' } else { '[\$set:contains \$s \$i]' }
			body := '[\$count [?for [in \$i [\$range 1 1000]] [where ${w}] [yield \$i]]]'
			def_rc, in_def := sc_run(cx, '${sc_lib} [?def c (\$s) ${body}] [\$c ${s}]')
			top_rc, top := sc_run(cx, '${sc_lib} [?let [= \$s ${s}] ${body}]')
			assert def_rc == 0 && top_rc == 0 && in_def == top, '${w} over ${s}: in a def rc ${def_rc} ${in_def}, top level rc ${top_rc} ${top}'
			// cx-core-code#276: the set a [?fn]'s capture (a free name of the
			// run, read once — CRun.exec_sok), as the cost row writes it
			fn_rc, in_fn := sc_run(cx, '${sc_lib} [?let [= \$s ${s}] [= \$f [?fn () ${body}]] [\$f]]')
			assert fn_rc == 0 && in_fn == top, '${w} over ${s}: in a [?fn] capture rc ${fn_rc} ${in_fn}, top level ${top}'
		}
	}
	// the expected counts, written out
	rc, out := sc_run(cx, '${sc_lib} [?def c (\$s) [\$count [?for [in \$i [\$range 1 1000]] [where [not [\$set:contains \$s \$i]]] [yield \$i]]]] ([\$c [\$set:of (1, 2, 3)]], [\$c [\$set:of [\$range 5 400 5]]], [\$c [\$set:of (\'7\', 8.0e0, 9)]])')
	assert rc == 0 && out == '(997, 920, 999)', out
}
