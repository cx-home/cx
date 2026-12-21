module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// join_single_reader_test.v — cx-examples#249 (strings.md §3.5): a combinator
// chain written in place as `[$strings:join CHAIN sep]`'s first argument has
// the join as its one reader, as `[$count CHAIN]` has (code.md §6.7,
// cx-private#1866 (a)): each member is written as it is pulled, so no stage
// holds the members it has passed. The answer is the forced sequence's join —
// the same text, the same first err member, the same refusal naming the same
// position — which the bound form ([?let] the chain, then join the binding:
// a binding may be read again, so it is forced) answers. Before, the chain was
// forced as a sequence and then joined: k-nucleotide's third sequence
// (2,083,334 lines at fasta 25,000,000) held 380 MB to join 125 MB.

const join_n = 4_000_000

const join_budget_bytes = i64(160_000_000)

fn join_run(cx string, prog string) (int, string) {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read -e ${os.quoted_path(prog)}')
	return res.exit_code, res.output.trim_space()
}

// no_at drops the `at='line:col'` an err value carries: the two forms place
// the call at different columns.
fn no_at(s string) string {
	i := s.index("at='") or { return s }
	k := s[i + 4..].index("'") or { return s }
	return s[..i] + no_at(s[i + 4 + k + 1..])
}

const strs = "[?lib 'cx-stdlib/strings' as=str] "

fn test_a_chain_in_place_joins_as_its_forced_sequence() {
	cx := testenv.cx_bin()
	// [chain, separator, the answer when it is a plain text ('' = compare only)]
	cases := [
		['[?drop 1 (\'a\', \'b\', \'c\')]', "' '", "'b c'"],
		['[?map [\$range 1 5] [using [* _ 2]]]', "','", "'2,4,6,8,10'"],
		['[?filter (\'x\', 1.5, true, \'y\') [using [?fn (\$v) true]]]', "'-'", "'x-1.5-true-y'"],
		['[?take-while [?drop 1 (\'>a\', \'GG\', \'TA\', \'>b\', \'CC\')] [using [?fn (\$l) [not [\$str:starts-with \$l \'>\']]]]]', "''", 'GGTA'],
		['[?drop 3 (\'a\', \'b\', \'c\')]', "','", "''"],
		// a member with no text: the refusal names member 2
		['[?map (1, 2, 3) [using [?fn (\$x) [?match \$x [case 2 [a]] [else \$x]]]]]', "','", ''],
		// an err member: the first one, in sequence order
		['[?map (1, 2, 3) [using [?fn (\$x) [?match \$x [case 1 \$x] [case 2 [err code=x message=two]] [else [err code=x message=three]]]]]]', "','", ''],
		// a separator that is not a string: the call's own answer
		['[?drop 1 (\'a\', \'b\')]', '5', ''],
	]
	for cs in cases {
		inplace_rc, inplace := join_run(cx, strs + '[\$str:join ${cs[0]} ${cs[1]}]')
		bound_rc, bound := join_run(cx, strs + '[?let [= \$s ${cs[0]}] [\$str:join \$s ${cs[1]}]]')
		assert inplace_rc == bound_rc && no_at(inplace) == no_at(bound), 'join of ${cs[0]} in place: rc ${inplace_rc} ${inplace} against the bound chain: rc ${bound_rc} ${bound}'
		if cs[2] != '' {
			assert inplace_rc == 0 && inplace == cs[2], 'join of ${cs[0]}: ${inplace}'
		}
	}
	_, refused := join_run(cx, strs + '[\$str:join ${cases[5][0]} \',\']')
	assert refused.contains('member 2'), refused
	_, erred := join_run(cx, strs + '[\$str:join ${cases[6][0]} \',\']')
	assert erred.contains('two') && !erred.contains('three'), erred
}

fn test_a_chain_in_place_is_joined_holding_no_members() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-join-249-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut lines := []string{cap: 2_000_002}
	lines << '>ONE'
	for k in 1 .. 2_000_001 {
		lines << 'L${k % 10}'
	}
	lines << '>TWO'
	path := os.join_path(dir, 'lines.txt')
	os.write_file(path, lines.join('\n') + '\n') or { panic(err) }
	rc, n := join_run(cx, strs + '[\$str:length [\$str:join [?map [\$range 1 ${join_n}] [using [?fn (\$i) \'ab\']]] \'\']]')
	assert rc == 0 && n == '${2 * join_n}', n
	rc2, m := join_run(cx, strs + "[?lib 'cx-stdlib/io' as=io] [?let [= \$h [\$io:open \"${path}\" \"r\"]] [\$str:length [\$str:join [?take-while [?drop 1 [\$io:line-iter \$h]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']]]")
	assert rc2 == 0 && m == '4000000', m
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < join_budget_bytes, 'a chain joined in place peaked at ${peak} B resident (budget ${join_budget_bytes} B; cx ${cx})'
}

// cx-examples#249 (k-nucleotide's dna def): the same readers inside a [?def]
// body, over the def's parameter — `[$strings:upper [$strings:join CHAIN '']]`
// and `[$count CHAIN]` with the chain written in place over a line iterator
// the caller passes — are its one reader as they are at the top level. The
// compiled def evaluated the chain as the call's argument and forced it whole:
// every line the chain kept stayed in its memo while it was joined (dna: 2.08
// million lines, peak 536-660 MiB at fasta 25,000,000 against 166 MiB on the
// walker; here 336 MB and 253 MB against 22 MB and 10 MB).
fn test_a_chain_in_place_in_a_def_body_holds_no_members() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-join-249d-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut lines := []string{cap: 4_000_002}
	lines << '>ONE'
	for k in 1 .. 4_000_001 {
		lines << 'l${k % 10}'
	}
	lines << '>TWO'
	path := os.join_path(dir, 'lines.txt')
	os.write_file(path, lines.join('\n') + '\n') or { panic(err) }
	small := os.join_path(dir, 'small.txt')
	os.write_file(small, '>ONE\nl1\n>THREE\nggt\nac\n>FOUR\nzz\n') or { panic(err) }
	io := "[?lib 'cx-stdlib/io' as=io] "
	dna := "[?def dna (\$lines) [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']]] "
	cnt := "[?def cnt (\$lines) [\$count [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>TWO']]]]]]] "
	// the answers: the walker's (the bound form's) text and count
	rc0, a0 := join_run(cx, strs + io + dna + '[\$dna [\$io:line-iter [\$io:open "${small}" "r"]]]')
	assert rc0 == 0 && a0.trim("'") == 'GGTAC', a0
	rc1, a1 := join_run(cx, strs + io + cnt + '[\$cnt [\$io:line-iter [\$io:open "${small}" "r"]]]')
	assert rc1 == 0 && a1 == '0', a1
	rc2, a2 := join_run(cx, strs + io + dna.replace("'>THREE'", "'>ONE'") + '[\$str:length [\$dna [\$io:line-iter [\$io:open "${path}" "r"]]]]')
	assert rc2 == 0 && a2 == '8000000', a2
	rc3, a3 := join_run(cx, strs + io + cnt.replace("'>TWO'", "'>ONE'") + '[\$cnt [\$io:line-iter [\$io:open "${path}" "r"]]]')
	assert rc3 == 0 && a3 == '4000002', a3
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < join_budget_bytes, 'a chain joined or counted in place in a def body peaked at ${peak} B resident (budget ${join_budget_bytes} B; cx ${cx})'
}

// ...and a def body beside it that reads no chain of its own keeps its compiled
// path: k-nucleotide's main-lines joins its [par] reports (each a sibling def's
// call) after dna has read the line iterator. Handed to the walker from the
// compiled run, the [par] map's sibling def was no callable (E_NO_CALLABLE),
// and the bail's rerun of the body walked the trimmed line iterator again
// (CXER0105). The module form, as the game's run.cx calls it.
fn test_a_par_join_of_sibling_defs_beside_a_streamed_def_answers() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-join-249m-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut lines := ['>ONE']
	for _ in 0 .. 10_000 {
		lines << 'aa'
	}
	lines << '>THREE'
	for _ in 0 .. 10 {
		lines << 'gg'
	}
	lines << '>X'
	path := os.join_path(dir, 'in.txt')
	os.write_file(path, lines.join('\n') + '\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'lib.cx'), "[?lib 'cx-stdlib/strings' as=str]\n" +
		"[?def dna (\$lines) [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']]]\n" +
		'[?def rep (\$d \$j) [?str "{\$j}:{[\$str:length \$d]}"]]\n' +
		"[?def ml scope=public (\$lines) [?let [= \$d [\$dna \$lines]] [\$str:join [?map (1, 2) [using [?fn (\$j) [\$rep \$d \$j]]] [par]] ',']]]\n") or {
		panic(err)
	}
	main := os.join_path(dir, 'main.cx')
	os.write_file(main, "[?lib './lib.cx' as=s] [?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/env' as=env]\n" +
		'[?do [\$io:write-file "/dev/stdout" [\$s:ml [\$io:line-iter [\$io:open "${path}" "r"]]]] [\$env:exit 0]]\n') or {
		panic(err)
	}
	res := os.execute('cd ${os.quoted_path(dir)} && CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all main.cx')
	assert res.exit_code == 0 && res.output.trim_space() == '1:20,2:20', 'rc ${res.exit_code}: ${res.output}'
}
