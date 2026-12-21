module main

import os
import testenv

// native_first_match_test.v — a native [$first [?for … [take 1] [yield E]]]
// answers the comprehension's first yield as the loop makes it
// (https://github.com/cx-home/cx-private/issues/2052, fasta's draw: each of
// 250 M letters took the first letter whose cumulative probability exceeds
// the draw, and the comprehension built a fresh array, pushed the letter,
// and the round's arena check measured and copied it, before [$first] read
// item 1). The fold keeps no collection: the first yield is the answer and
// the loop ends there; no yield leaves the call to the walker (its answer
// for an empty collection). [$first] is a prefix consumer (CRun.for_step
// bounds its comprehension to one yield: NFor.ptake), so a comprehension
// with no [take 1] under it takes its first yield too; [$last] reads the
// whole collection, which is collected as before. walker == native in every
// case.

// fasta's draw: the first letter of a (probability, letter) table whose
// cumulative probability exceeds R (each program calls its def past the sync
// mode's hot count, 2)
const nfirst_draw = '[?const rows ((0.27e0, \'a\'), (0.39e0, \'c\'), (0.51e0, \'g\'), (0.78e0, \'t\'), (1.0e0, \'N\'))]
[?def pick (\$r) [\$first [?for [in (\$p, \$l) \$rows] [where [> \$p \$r]] [take 1] [yield \$l]]]]
[?def line (\$n) [?reduce [\$range 1 \$n] [using [?fn (\$t \$i) [\$concat \$t [\$pick [/ [cast [% [* \$i 3877] 1000] :float] 1000.0e0]]]]] [init \'\']]]
[?for [in \$k (5, 60, 60, 61, 7)] [yield [\$line \$k]]]'

// an int first with a [where], over a range
const nfirst_int = '[?def f (\$n) [\$first [?for [in \$i [\$range 1 \$n]] [where [= [\$mod \$i 7] 0]] [take 1] [yield [* \$i \$i]]]]]
[?for [in \$k (10, 100, 1000, 70, 700, 8)] [yield [\$f \$k]]]'

// no yield: the walker's answer for the empty collection (native leaves the
// run); the calls past the sync mode's compile that run native come first
const nfirst_none = '[?def f (\$n) [\$first [?for [in \$i [\$range 1 \$n]] [where [> \$i 1000]] [take 1] [yield \$i]]]]
[?for [in \$k (2000, 3000, 2500, 4000, 5, 1500, 6)] [yield [\$f \$k]]]'

// no [take 1]: [\$first] bounds its comprehension to one yield as the walker does
const nfirst_all = '[?def f (\$n) [\$first [?for [in \$i [\$range 1 \$n]] [where [= [\$mod \$i 7] 0]] [yield [* \$i \$i]]]]]
[?for [in \$k (10, 100, 1000, 70, 700, 8)] [yield [\$f \$k]]]'

// [\$last]: the whole collection, collected and read as before
const nfirst_last = '[?def f (\$n) [\$last [?for [in \$i [\$range 1 \$n]] [where [= [\$mod \$i 7] 0]] [yield [* \$i \$i]]]]]
[?for [in \$k (10, 100, 1000, 70, 700, 8)] [yield [\$f \$k]]]'

fn nfirst_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// nfirst_check runs PROGRAM on the walker and native: native answers the
// walker's text, something ran native, and a [$first] took its
// comprehension's first yield exactly when TAKES
fn nfirst_check(dir string, program string, takes bool, may_bail bool) {
	walker := nfirst_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	native := nfirst_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == walker.exit_code, 'native rc ${native.exit_code} vs walker ${walker.exit_code}: ${native.output}'
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	if !may_bail {
		assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	}
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	got := lines.filter(it == 'cx-native: first takes its comprehension\'s first yield').len > 0
	assert got == takes, 'first takes ${got}, expected ${takes}: ${native.output}'
}

fn test_a_native_first_takes_its_comprehension_s_first_yield() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nfirst_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nfirst_check(dir, nfirst_draw, true, false)
	nfirst_check(dir, nfirst_int, true, false)
	nfirst_check(dir, nfirst_none, true, true)
	nfirst_check(dir, nfirst_all, true, false)
	nfirst_check(dir, nfirst_last, false, false)
}
