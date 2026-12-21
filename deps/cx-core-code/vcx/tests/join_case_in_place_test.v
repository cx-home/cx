module main

import code
import cx
import os
import testenv

// join_case_in_place_test.v — cx-examples#249 (strings.md §3.3): a join
// written in place as the argument of `upper` or `lower` — `[$strings:upper
// [$strings:join CHAIN sep]]`, the join that is its chain's one reader (§3.5)
// — has the case verb as its own one reader: an all-ASCII joined text is cased
// in the join's own buffer, so the text is held once, not twice. The answer is
// the case verb's over the bound join (a binding may be read again, so its
// text is never cased in place): the same text, the same err, the same
// refusal, and no member or binding the text was made from changes. Before,
// k-nucleotide's third sequence was joined into a 134 MB buffer and
// upper-cased into a second 125 MB one; the first, garbage from then on, was
// kept through the [par] reports in some runs by a stack word that named it.

const case_n = 100_000

// a 100-letter member: the joined text is 10,000,000 bytes
const case_member = 'abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuv'

fn case_run(cxb string, prog string) (int, string) {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cxb)} --allow-read -e ${os.quoted_path(prog)}')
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

// The allocation tests run in a child of this test binary with CX_NATIVE=0,
// as every program this file runs through cx does (case_run): with the native
// backend on, a lambda of the chain ([?take-while]'s predicate, [?map]'s
// function) turns native once it is hot, on a background build that lands at
// a call the box's load decides, and from then each call allocates the native
// call's conversions — the take-while chain's 10 MB join read 74.6 MB on the
// walker and 133.6 MB native. A join-alone run before the landing against a
// cased run after it read +59 MB (74,434,617 against 133,730,330) with the
// case verb casing in place; with a fresh native cache three runs of four
// failed so. The child holds the walker for both measures; the subprocess
// tests run in this process only.
const alloc_child_env = 'CX_JOIN_CASE_ALLOC_CHILD'

fn in_alloc_child() bool {
	return os.getenv(alloc_child_env) == '1'
}

fn test_the_allocation_tests_run_in_a_child_with_the_native_backend_off() {
	if in_alloc_child() {
		return
	}
	mut env := os.environ()
	env[alloc_child_env] = '1'
	env['CX_NATIVE'] = '0'
	mut p := os.new_process(os.executable())
	p.set_environment(env)
	p.run()
	p.wait()
	rc := p.code
	p.close()
	assert rc == 0, 'the allocation tests failed in their CX_NATIVE=0 child (exit ${rc}) — its own output above names the case'
}

fn test_a_case_verb_over_a_join_in_place_answers_as_over_the_bound_join() {
	if in_alloc_child() {
		return
	}
	cxb := testenv.cx_bin()
	// [verb, chain, separator, the answer when it is a plain text ('' = compare only)]
	cases := [
		['upper', '[?drop 1 (\'x\', \'ab\', \'cd\')]', "' '", "'AB CD'"],
		['lower', '[?drop 1 (\'X\', \'Ab\', \'CD\')]', "'-'", 'ab-cd'],
		['upper', '[?map [\$range 1 3] [using [?fn (\$i) \'q\']]]', "''", 'QQQ'],
		// not all ASCII: the full mapping lengthens ß
		['upper', '[?drop 0 (\'stra\', \'ße\')]', "''", 'STRASSE'],
		// Final_Sigma reads the whole joined text, not a member
		['lower', '[?drop 0 (\'ΟΔΟ\', \'Σ\')]', "''", "'οδος'"],
		// ASCII members, a separator that is not
		['upper', '[?drop 0 (\'a\', \'b\')]', "'·'", "'A·B'"],
		['upper', '[?drop 3 (\'a\', \'b\', \'c\')]', "','", "''"],
		// a member with no text: the join's refusal
		['upper', '[?map (1, 2, 3) [using [?fn (\$x) [?match \$x [case 2 [a]] [else \'x\']]]]]', "','", ''],
		// an err member: the first one, in sequence order
		['lower', '[?map (1, 2, 3) [using [?fn (\$x) [?match \$x [case 1 \'x\'] [case 2 [err code=x message=two]] [else [err code=x message=three]]]]]]', "','", ''],
		// a separator that is not a string: the join's own answer
		['upper', '[?drop 1 (\'a\', \'b\')]', '5', ''],
	]
	for cs in cases {
		inplace_rc, inplace := case_run(cxb, strs + '[\$str:${cs[0]} [\$str:join ${cs[1]} ${cs[2]}]]')
		bound_rc, bound := case_run(cxb, strs + '[?let [= \$j [\$str:join ${cs[1]} ${cs[2]}]] [\$str:${cs[0]} \$j]]')
		assert inplace_rc == bound_rc && no_at(inplace) == no_at(bound), '${cs[0]} of the join of ${cs[1]} in place: rc ${inplace_rc} ${inplace} against the bound join: rc ${bound_rc} ${bound}'
		if cs[3] != '' {
			assert inplace_rc == 0 && inplace == cs[3], '${cs[0]} of the join of ${cs[1]}: ${inplace}'
		}
	}
	_, refused := case_run(cxb, strs + '[\$str:upper [\$str:join ${cases[7][1]} \',\']]')
	assert refused.contains('member 2'), refused
	_, erred := case_run(cxb, strs + '[\$str:lower [\$str:join ${cases[8][1]} \',\']]')
	assert erred.contains('two') && !erred.contains('three'), erred
}

fn test_the_text_cased_in_place_leaves_what_it_was_made_from() {
	if in_alloc_child() {
		return
	}
	cxb := testenv.cx_bin()
	// a bound member, a literal member read twice, and the bound join itself
	rc, out := case_run(cxb, strs + '[?let [= \$a \'ab\'] [= \$u [\$str:upper [\$str:join [?drop 0 (\$a, \$a)] \'-\']]] [= \$v [\$str:upper [\$str:join [?drop 0 (\'cd\', \$a)] \'\']]] [= \$w [\$str:upper [\$str:join [?drop 0 (\'cd\', \$a)] \'\']]] [= \$j [\$str:join [?drop 0 (\$a, \'cd\')] \'\']] [= \$k [\$str:upper \$j]] [?str "{\$a} {\$u} {\$v} {\$w} {\$j} {\$k}"]]')
	assert rc == 0 && out == "'ab AB-AB CDAB CDAB abcd ABCD'", out
}

// case_allocated answers the bytes `src` allocates, run in this process (the
// CX_NATIVE=0 child): the least of three runs, `gc_total_allocated()` deltas
// (exact in one thread, whatever the collector retains —
// async_conc_umbrella_test's measure).
fn case_allocated(src string) i64 {
	mut best := i64(-1)
	for _ in 0 .. 3 {
		gc_collect()
		a0 := gc_total_allocated()
		mut env := code.new_env()
		p := cx.parse_program(src) or { panic('parse failed: ${err}') }
		code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		gc_collect()
		d := i64(gc_total_allocated()) - i64(a0)
		if best < 0 || d < best {
			best = d
		}
	}
	return best
}

fn test_a_case_verb_over_a_join_in_place_holds_the_text_once() {
	if !in_alloc_child() {
		return
	}
	chain := '[?map [\$range 1 ${case_n}] [using [?fn (\$i) \'${case_member}\']]]'
	text := i64(100 * case_n)
	join_only := case_allocated(strs + '[\$str:length [\$str:join ${chain} \'\']]')
	assert join_only > text, 'the join allocated ${join_only} B for a ${text}-byte text'
	for verb in ['upper', 'lower'] {
		cased := case_allocated(strs + '[\$str:length [\$str:${verb} [\$str:join ${chain} \'\']]]')
		// a second copy of the text was ${text} B more; in place, the case
		// verb allocates nothing of the text's size
		assert cased - join_only < text / 8, '${verb} of a ${text}-byte join in place allocated ${cased - join_only} B more than the join alone (${cased} against ${join_only})'
	}
	// the bound join is read again, so its case verb makes the second copy
	bound := case_allocated(strs + '[?let [= \$j [\$str:join ${chain} \'\']] [\$str:length [\$str:upper \$j]]]')
	assert bound - join_only >= text, 'upper of the bound join allocated ${bound - join_only} B more than the join alone: the copy it must make'
}

// the port's own shape: the case verb over the join is a def's whole body, in
// tail position (eval_call_tail), its chain a [?take-while] over a [?map]
const tail_def = "[?def dna (\$n \$v) [\$str:upper [\$str:join [?take-while [?map [\$range 1 \$n] [using [?fn (\$i) \$v]]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']]] "

fn test_a_case_verb_over_a_join_in_place_in_a_defs_tail_answers_as_over_the_bound_join() {
	if in_alloc_child() {
		return
	}
	cxb := testenv.cx_bin()
	bound_def := "[?def bnd (\$n \$v) [?let [= \$j [\$str:join [?take-while [?map [\$range 1 \$n] [using [?fn (\$i) \$v]]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']] [\$str:upper \$j]]] "
	for args in ["3 'ab'", "2 'straße'", "0 'x'", "2 5"] {
		tail_rc, tail := case_run(cxb, strs + tail_def + '[\$dna ${args}]')
		bound_rc, bound := case_run(cxb, strs + bound_def + '[\$bnd ${args}]')
		assert tail_rc == bound_rc && no_at(tail) == no_at(bound), 'dna ${args} in tail: rc ${tail_rc} ${tail} against the bound join: rc ${bound_rc} ${bound}'
	}
	rc, out := case_run(cxb, strs + tail_def + "[\$dna 3 'ab']")
	assert rc == 0 && out == 'ABABAB', out
}

fn test_a_case_verb_over_a_join_in_place_in_a_defs_tail_holds_the_text_once() {
	if !in_alloc_child() {
		return
	}
	chain := "[?take-while [?map [\$range 1 ${case_n}] [using [?fn (\$i) '${case_member}']]] [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]"
	text := i64(100 * case_n)
	// the streamed join alone, as the case verb's argument streams it (a join
	// that is itself a def's tail answer takes another path, not this one)
	join_only := case_allocated(strs + "[\$str:length [\$str:join ${chain} '']]")
	assert join_only > text, 'the join allocated ${join_only} B for a ${text}-byte text'
	cased := case_allocated(strs + "[?def dna () [\$str:upper [\$str:join ${chain} '']]] [\$str:length [\$dna]]")
	assert cased - join_only < text / 8, "upper of a ${text}-byte join in place in a def's tail allocated ${cased - join_only} B more than the join alone (${cased} against ${join_only})"
}

// a streamed join no case verb asked for its buffer leaves no pointer to it on
// the env (a stale one kept k-nucleotide's 134 MB join live with CX_NATIVE=0)
fn test_a_join_no_case_verb_reads_leaves_no_pointer_to_its_buffer() {
	if !in_alloc_child() {
		return
	}
	chain := '[?map [\$range 1 1000] [using [?fn (\$i) \'${case_member}\']]]'
	for src in ['[\$str:length [\$str:join ${chain} \'\']]', '[\$str:length [\$str:title [\$str:join ${chain} \'\']]]',
		'[?let [= \$j [\$str:join ${chain} \'\']] [\$str:length [\$str:upper \$j]]]',
		'[\$str:length [\$str:upper [\$str:join ${chain} \'\']]]'] {
		mut env := code.new_env()
		p := cx.parse_program(strs + src) or { panic('parse failed: ${err}') }
		code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		assert env.join_fresh == unsafe { nil } && !env.join_want, '${src}: the env still names the join buffer'
	}
}
