module main

import os
import testenv

// compiled_string_eq_test.v — https://github.com/cx-home/cx-core-code/issues/449:
// exec_node answers `=` / `!=` on two strings (or two atoms) in place; this
// is the guard that the answer is the walker's. The same pairs, each passed
// through a [?def]'s parameters (the operands are slots, not literals) and once
// against a literal, are answered by the compiled run and by the walker
// (CX_COMPILED_DEFS=0) alike: equal strings, same length and unequal,
// different lengths, empty against empty and against non-empty, multi-byte
// text, atom against atom, an atom against a string of its name (false, both
// ways), a string against a time and two time-shaped strings, a string against
// a duration and two duration-shaped strings, two times and two durations by
// value, a string against an int, a meta-wrapped string, a string built at run
// time — `!=` of each. e and l are called 80 times before the read. Green
// before the arm and after it.

const cse_program = '[?def e (\$a \$b) ([= \$a \$b], [!= \$a \$b])]
[?def l (\$a) ([= \$a "abc"], [!= \$a "abc"], [= "abc" \$a], [!= "abc" \$a])]
[?def all (\$k)
  ([\$e "abc" "abc"], [\$e "abc" "abd"], [\$e "abc" "abcd"], [\$e "abcd" "abc"],
   [\$e "" ""], [\$e "" "a"], [\$e "a" ""],
   [\$e "héllo wörld ✓" "héllo wörld ✓"], [\$e "héllo" "hèllo"], [\$e "✓" "✗"],
   [\$e :gold :gold], [\$e :gold :silver], [\$e :gold "gold"], [\$e "gold" :gold],
   [\$e "07:32:00" 07:32:00], [\$e 07:32:00 "07:32:00"], [\$e "07:32:00" "07:32:00.0"],
   [\$e 07:32:00 07:32:00.0], [\$e "07:32:00" "07:32:00"],
   [\$e "1s" 1s], [\$e 1s "1s"], [\$e "1s" "1000ms"], [\$e 1s 1000ms], [\$e "1s" "1s"],
   [\$e "7" 7], [\$e 7 "7"], [\$e "7.0" 7.0], [\$e "true" true], [\$e "null" null],
   [\$e [?meta {a: 1} "x"] "x"], [\$e "x" [?meta {a: 1} "x"]],
   [\$e [\$string \$k] "12"], [\$e [\$string \$k] "13"],
   [\$l "abc"], [\$l "abd"], [\$l ""], [\$l :abc])]
[?let [= \$w [\$count [?for [in \$i [\$range 1 80]] [yield [\$all \$i]]]]] [\$all 12]]'

fn cse_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(cse_program)}')
}

fn test_compiled_string_eq_answers_as_the_walker() {
	walker := cse_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := cse_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	// e and l hold every = / != of the pairs and take the compiled tree; all
	// (a time literal among its arguments) may stay on the walker and calls them
	refused := lines.filter(it.starts_with('cx-compiled: refused (a'))
	assert refused.len == 0, 'the compiled tree refused e or l: ${refused}'
	got := lines.filter(!it.starts_with('cx-')).join('\n')
	assert got == walker.output.trim_space(), 'compiled ${got} vs walker ${walker.output}'
	// the walker's own answers, so a shared wrong answer is caught too
	w := walker.output
	assert w.count('true') > 20 && w.count('false') > 20, w
}

fn test_the_walker_answers_the_type_strict_pairs() {
	ev := fn (prog string) string {
		cx := testenv.cx_bin()
		r := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert r.exit_code == 0, r.output
		return r.output.trim_space()
	}
	assert ev('[= :gold "gold"]') == 'false'
	assert ev('[= "07:32:00" 07:32:00]') == 'false'
	assert ev('[= "1s" "1000ms"]') == 'false'
	assert ev('[= 1s 1000ms]') == 'true'
	assert ev('[= "héllo wörld ✓" "héllo wörld ✓"]') == 'true'
}
