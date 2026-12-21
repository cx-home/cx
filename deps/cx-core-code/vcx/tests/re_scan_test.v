module main

import code
import cx
import os
import testenv

// re_scan_test.v — cx-examples#249 (re.md §4.2, §4.4, §7): re:replace,
// re:replace-first and re:find-all-text take each match as it is found and
// keep none of them; replace copies the text between matches once, straight
// into its answer. The answers are what the collected form answered: the
// zero-width advance by one codepoint, every template token, a compile
// refusal, then a max-match-bytes overrun anywhere in the subject (replace-first
// included), then a template refusal. Before, replace held every match's span
// set beside two copies of each segment and copied its answer a last time:
// regex-redux's first replace over a 50 MB text peaked at 344 MB.

const rs_pre = "[?lib 'cx-stdlib/re' as=re] [?lib 'cx-stdlib/strings' as=str] "

// rs_first answers the first line `prog` prints: its answer, or an err
// value without the `at='line:col'` it carries and the report cx writes after
// it on stderr
fn rs_first(cxb string, prog string) string {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cxb)} -e ${os.quoted_path(rs_pre + prog)}')
	return rs_no_at(res.output.trim_space().all_before('\n').all_before('error: the result carries'))
}

fn rs_no_at(s string) string {
	i := s.index("at='") or { return s }
	k := s[i + 4..].index("'") or { return s }
	return s[..i] + rs_no_at(s[i + 4 + k + 1..])
}

fn test_replace_and_find_all_text_answer_as_the_collected_form() {
	cxb := testenv.cx_bin()
	// [program, the first line it prints], as cx-private efea3c707 printed them
	cases := [
		['[\$re:replace [\$re:compile "\\n"] "a\\nb\\nc" \'\']', 'abc'],
		['[\$re:replace-first [\$re:compile "\\n"] "a\\nb\\nc" \'\']', "'ab\\nc'"],
		['[\$re:replace [\$re:compile "(b)(c)?"] "abcab" \'<\$0|\$1|\${2}0|\$\$>\']', "'a<bc|b|c0|\$>a<b|b|0|\$>'"],
		['[\$re:replace [\$re:compile "(?P<x>b)"] "abab" \'[\${x}]\']', "'a[b]a[b]'"],
		['[\$re:replace-first [\$re:compile "y"] "xyzy" \'\$0\$0\']', 'xyyzy'],
		// no match: the subject
		['[\$re:replace [\$re:compile "q"] "xyz" \'Q\']', 'xyz'],
		// zero-width matches advance one codepoint
		['[\$re:replace [\$re:compile "a*"] "baab" \'-\']', "'-b--b-'"],
		['[\$re:find-all-text [\$re:compile "a*"] "baab"]', "('', aa, '', '')"],
		['[\$re:replace [\$re:compile ""] "éa" \'|\']', "'|é|a|'"],
		['[\$re:find-all-text [\$re:compile ""] "éa"]', "('', '', '')"],
		// a max-match-bytes overrun, also past replace-first's one match and
		// ahead of a template refusal
		['[\$re:replace [\$re:compile-with-flags ".*" {"max-match-bytes": 3}] "aaaaaaaaaa" \'x\']', "[err code=cx-err:CXER3203 message='E_RE_MATCH_BYTES_EXCEEDED: match of 10 bytes exceeds budget 3' ]"],
		['[\$re:replace-first [\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}] "xyyyy" \'z\']', "[err code=cx-err:CXER3203 message='E_RE_MATCH_BYTES_EXCEEDED: match of 4 bytes exceeds budget 2' ]"],
		['[\$re:replace [\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}] "xyyyy" \'\$5\']', "[err code=cx-err:CXER3203 message='E_RE_MATCH_BYTES_EXCEEDED: match of 4 bytes exceeds budget 2' ]"],
		['[\$re:find-all-text [\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}] "xyyyy"]', "[err code=cx-err:CXER3203 message='E_RE_MATCH_BYTES_EXCEEDED: match of 4 bytes exceeds budget 2' ]"],
		// a template refusal, whether the subject matches or not (§4.4)
		['[\$re:replace [\$re:compile "x"] "xyz" \'\$5\']', "[err code=cx-err:CXER3202 message='E_RE_GROUP_NOT_FOUND: the replace template references \$5, group 5 — the pattern has groups 0..0 (write \${N} to follow a group with a digit)' ]"],
		['[\$re:replace [\$re:compile "q"] "xyz" \'\$5\']', "[err code=cx-err:CXER3202 message='E_RE_GROUP_NOT_FOUND: the replace template references \$5, group 5 — the pattern has groups 0..0 (write \${N} to follow a group with a digit)' ]"],
		['[\$re:replace [\$re:compile "("] "x" \'y\']', "[err code=cx-err:CXER3201 message='E_RE_PATTERN_INVALID: CXER3201:E_RE_PATTERN_INVALID: (' ]"],
		['[\$str:length [\$re:replace [\$re:compile "\\n"] [\$str:repeat "abc\\n" 100000] \'\']]', '300000'],
	]
	for cs in cases {
		got := rs_first(cxb, cs[0])
		assert got == cs[1], '${cs[0]}: ${got}'
	}
}

const rs_lines = 170_000

// a 60-letter line and its newline: the text is 10,370,000 bytes
const rs_mk = '[\$str:repeat "${'acgtacgtac'.repeat(6)}\\n" ${rs_lines}]'

// rs_allocated answers the bytes `src` allocates in this process: the least
// of three runs, gc_total_allocated deltas (no def or lambda in these
// programs, so no native build thread allocates beside them)
fn rs_allocated(src string) i64 {
	mut best := i64(-1)
	for _ in 0 .. 3 {
		gc_collect()
		a0 := gc_total_allocated()
		mut env := code.new_env()
		p := cx.parse_program(rs_pre + src) or { panic('parse failed: ${err}') }
		code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		gc_collect()
		d := i64(gc_total_allocated()) - i64(a0)
		if best < 0 || d < best {
			best = d
		}
	}
	return best
}

fn test_replace_writes_its_answer_once_and_keeps_no_match() {
	text := i64(61 * rs_lines)
	base := rs_allocated('[\$str:length ${rs_mk}]')
	// every newline replaced: 170,000 matches
	all := rs_allocated('[\$str:length [\$re:replace [\$re:compile "\\n"] ${rs_mk} \'\']]') - base
	// the answer's text once, and a span set per match while it is read: 14.5
	// MB here, where the collected form allocated 66.6 MB (6.4x the text)
	assert all < text + 40 * rs_lines, 'replace over a ${text}-byte text with ${rs_lines} matches allocated ${all} B'
	first := rs_allocated('[\$str:length [\$re:replace-first [\$re:compile "\\n"] ${rs_mk} \'\']]') - base
	assert first < text + text / 8, 'replace-first over a ${text}-byte text allocated ${first} B'
}

fn test_find_all_text_keeps_no_span_set() {
	base := rs_allocated('[\$str:length ${rs_mk}]')
	lines := rs_allocated('[\$count [\$re:find-all-text [\$re:compile "[^\\n]+"] ${rs_mk}]]') - base
	// each line's text and its value, and the sequence of them: 159 B a
	// 60-letter line, where the span sets kept beside them made it 207 B
	assert lines < 180 * rs_lines, 'find-all-text of ${rs_lines} lines allocated ${lines} B (${lines / rs_lines} B a line)'
}

// [$strings:join [$re:find-all-text RX S] sep] with find-all-text written in
// place answers as the join of the bound sequence (strings.md §3.5): the
// matches' texts in order, '' for an empty match, the separator between
// every two; and whatever the fused join does not take (a separator or a
// subject that is not a string, a value that is not a compiled pattern, a
// max-match-bytes budget) answers as before.
fn test_a_join_over_find_all_text_in_place_answers_as_over_the_bound_sequence() {
	cxb := testenv.cx_bin()
	// [pattern, subject, separator]
	cases := [
		['[\$re:compile "[^\\n]+"]', '"ab\\ncd\\n\\nef"', '"\\n"'],
		['[\$re:compile ".{1,2}"]', '"abcde"', "'-'"],
		['[\$re:compile "a*"]', '"baab"', "'|'"],
		['[\$re:compile ""]', '"éa"', "','"],
		['[\$re:compile "q"]', '"xyz"', "','"],
		['[\$re:compile "[a-z]+"]', '"12 ab 34 cd"', "''"],
		['[\$re:compile "b"]', '"abc"', '5'],
		['[\$re:compile "b"]', '7', "','"],
		['"b"', '"abc"', "','"],
		['[\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}]', '"xyyyy"', "','"],
		['[\$re:compile-with-flags "x|y+" {"max-match-bytes": 9}]', '"xyyyy"', "','"],
		// `.{1,N}`: each run of up to N codepoints within a line (re.md §4.1:
		// `.` stops at a newline unless dotall)
		['[\$re:compile ".{1,3}"]', '"abcdefg\\n\\nhi\\r\\njk\\n"', '"\\n"'],
		['[\$re:compile ".{1,1}"]', '"ab\\nc"', "','"],
		['[\$re:compile ".{1,2}"]', '"aé€b\\ncdé"', "'-'"],
		['[\$re:compile ".{1,2}"]', '""', "','"],
		['[\$re:compile ".{1,2}"]', '"\\n\\n"', "','"],
		['[\$re:compile ".{1,4}"]', '"\\nabcdefghij"', "''"],
		['[\$re:compile ".{1,1000}"]', '[\$str:repeat "abc" 700]', "'|'"],
		['[\$re:compile ".{1,01}"]', '"abc"', "','"],
		['[\$re:compile-with-flags ".{1,3}" {"dotall": true}]', '"ab\\ncdef"', "','"],
		['[\$re:compile-with-flags ".{1,3}" {"literal": true}]', '"x.{1,3}y"', "','"],
		['[\$re:compile-with-flags ".{1,3}" {"case-insensitive": true}]', '"abcd\\nE"', "','"],
	]
	for cs in cases {
		pre := '[?let [= \$rx ${cs[0]}] [= \$s ${cs[1]}] [= \$sep ${cs[2]}] '
		inplace := rs_first(cxb, pre + '[\$str:join [\$re:find-all-text \$rx \$s] \$sep]]')
		bound := rs_first(cxb, pre + '[?let [= \$t [\$re:find-all-text \$rx \$s]] [\$str:join \$t \$sep]]]')
		assert inplace == bound, 'join over find-all-text of ${cs[0]} in ${cs[1]} by ${cs[2]} in place: ${inplace} against the bound sequence: ${bound}'
		upper := rs_first(cxb, pre + '[\$str:upper [\$str:join [\$re:find-all-text \$rx \$s] \$sep]]]')
		bupper := rs_first(cxb, pre + '[?let [= \$t [\$re:find-all-text \$rx \$s]] [\$str:upper [\$str:join \$t \$sep]]]]')
		assert upper == bupper, 'upper of it: ${upper} against ${bupper}'
	}
	assert rs_first(cxb, '[\$str:join [\$re:find-all-text [\$re:compile ".{1,2}"] "abcde"] \'-\']') == 'ab-cd-e'
}

fn test_a_join_over_find_all_text_in_place_makes_no_member() {
	text := i64(61 * rs_lines)
	pre := '[?let [= \$rx [\$re:compile "[^\\n]+"]] [= \$t ${rs_mk}] '
	base := rs_allocated(pre + '[\$str:length \$t]]')
	joined := rs_allocated(pre + '[\$str:length [\$str:join [\$re:find-all-text \$rx \$t] "\\n"]]]') - base
	// the joined text once and a span set per match while it is read; the
	// members and their sequence were 159 B a line more
	assert joined < text + 40 * rs_lines, 'a join over find-all-text of ${rs_lines} lines in place allocated ${joined} B'
}

// A join over find-all-text of `.{1,N}` in place cuts each line into runs of
// up to N codepoints with no regex scan and writes them into one buffer of
// the joined text's length (re.md §4.1 `.` stops at a newline; strings.md §3.5):
// reverse-complement cuts 127 MB into 2,080,000 lines of 60 so. The scan made a
// span set per match and its buffer grew by doubling past the subject's size.
fn test_a_join_over_find_all_text_cutting_lines_writes_one_buffer_of_its_length() {
	cxb := testenv.cx_bin()
	text := i64(61 * rs_lines)
	flat := '[\$str:replace ${rs_mk} "\\n" \'\']'
	pre := '[?let [= \$rx [\$re:compile ".{1,60}"]] [= \$t ${flat}] '
	base := rs_allocated(pre + '[\$str:length \$t]]')
	joined := rs_allocated(pre + '[\$str:length [\$str:join [\$re:find-all-text \$rx \$t] "\\n"]]]') - base
	assert rs_first(cxb, '[?let [= \$t ${flat}] [\$str:length [\$str:join [\$re:find-all-text [\$re:compile ".{1,60}"] \$t] "\\n"]]]') == '${text - 1}'
	// the joined text once, and the program's own few tens of KB beside the
	// length-only base (a span set a match made it 40 B a line more)
	assert joined < text + 65536, 'a join over find-all-text of `.{1,60}` cutting ${rs_lines} lines allocated ${joined} B for a ${text - 1} B text'
	// over lines already cut, the joined text is the lines' letters and one
	// separator between every two
	pre2 := '[?let [= \$rx [\$re:compile ".{1,60}"]] [= \$t ${rs_mk}] '
	base2 := rs_allocated(pre2 + '[\$str:length \$t]]')
	joined2 := rs_allocated(pre2 + '[\$str:length [\$str:join [\$re:find-all-text \$rx \$t] "-"]]]') - base2
	assert joined2 < text + 65536, 'a join over find-all-text of `.{1,60}` over ${rs_lines} lines allocated ${joined2} B'
}

// rs_first_on is rs_first with the defs on the walker (CX_COMPILED_DEFS=0) or
// compiled, as a program runs them by default
fn rs_first_on(walker bool, cxb string, prog string) string {
	pre := if walker { 'CX_COMPILED_DEFS=0 ' } else { '' }
	res := os.execute('${pre}CX_NATIVE=0 ${os.quoted_path(cxb)} -e ${os.quoted_path(rs_pre + prog)}')
	return rs_no_at(res.output.trim_space().all_before('\n').all_before('error: the result carries'))
}

// rs_allocated_on is rs_allocated with every def on the walker (an armed,
// unbounded evaluation budget keeps the compiled path off) or compiled
fn rs_allocated_on(src string, walker bool) i64 {
	mut best := i64(-1)
	for _ in 0 .. 3 {
		gc_collect()
		a0 := gc_total_allocated()
		mut env := code.new_env()
		if walker {
			code.arm_eval_budget(mut env, 0, 0)
		}
		p := cx.parse_program(rs_pre + src) or { panic('parse failed: ${err}') }
		code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		gc_collect()
		d := i64(gc_total_allocated()) - i64(a0)
		if best < 0 || d < best {
			best = d
		}
	}
	return best
}

// The join over find-all-text in place is the same fused join in a def's body
// (strings.md §3.5, re.md §4.2): as the body's tail call and as a value a
// [?let] there binds, a def run compiled (compiled_def.v) and on the walker
// (its tail call, eval_call_tail). Reverse-complement's `reversed` def joins
// 2,080,000 lines of 60 so; its compiled body made every line a member and
// the sequence of them first, 159 B a line, then the join. Each answer is the
// join's over the bound sequence, refusals included.
fn test_a_join_over_find_all_text_in_a_defs_body_answers_as_over_the_bound_sequence() {
	cxb := testenv.cx_bin()
	defs := '[?def jt (\$rx \$s \$sep) [\$str:join [\$re:find-all-text \$rx \$s] \$sep]] ' +
		'[?def jl (\$rx \$s \$sep) [?let [= \$u [\$str:join [\$re:find-all-text \$rx \$s] \$sep]] [\$concat \$u "."]]] ' +
		'[?def jb (\$rx \$s \$sep) [?let [= \$t [\$re:find-all-text \$rx \$s]] [\$str:join \$t \$sep]]] '
	// [pattern, subject, separator]
	cases := [
		['[\$re:compile "[^\\n]+"]', '"ab\\ncd\\n\\nef"', '"\\n"'],
		['[\$re:compile "a*"]', '"baab"', "'|'"],
		['[\$re:compile ""]', '"éa"', "','"],
		['[\$re:compile "q"]', '"xyz"', "','"],
		['[\$re:compile "b"]', '"abc"', '5'],
		['[\$re:compile "b"]', '7', "','"],
		['"b"', '"abc"', "','"],
		['[\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}]', '"xyyyy"', "','"],
		['[\$re:compile ".{1,3}"]', '"abcdefg\\n\\nhi\\r\\njk\\n"', '"\\n"'],
		['[\$re:compile ".{1,2}"]', '"aé€b\\ncdé"', "'-'"],
		['[\$re:compile ".{1,2}"]', '""', "','"],
		['[\$re:compile-with-flags ".{1,3}" {"dotall": true}]', '"ab\\ncdef"', "','"],
	]
	for walker in [false, true] {
		for cs in cases {
			args := '${cs[0]} ${cs[1]} ${cs[2]}'
			bound := rs_first_on(walker, cxb, defs + '[\$jb ${args}]')
			tail := rs_first_on(walker, cxb, defs + '[\$jt ${args}]')
			assert tail == bound, 'walker ${walker}: a def joining find-all-text of ${cs[0]} in ${cs[1]} by ${cs[2]} in its tail: ${tail} against the bound sequence: ${bound}'
			let := rs_first_on(walker, cxb, defs + '[\$jl ${args}]')
			blet := rs_first_on(walker, cxb, defs + '[\$concat [\$jb ${args}] "."]')
			assert let == blet, 'walker ${walker}: the same under a [?let] in a def: ${let} against ${blet}'
		}
		assert rs_first_on(walker, cxb, defs + '[\$jt [\$re:compile ".{1,2}"] "abcde" \'-\']') == 'ab-cd-e'
	}
}

fn test_a_join_over_find_all_text_in_a_defs_body_writes_one_buffer_of_its_length() {
	text := i64(61 * rs_lines)
	flat := '[\$str:replace ${rs_mk} "\\n" \'\']'
	defs := '[?def jt (\$rx \$t) [\$str:join [\$re:find-all-text \$rx \$t] "\\n"]] ' +
		'[?def jl (\$rx \$t) [?let [= \$u [\$str:join [\$re:find-all-text \$rx \$t] "\\n"]] [\$str:length \$u]]] '
	pre := defs + '[?let [= \$rx [\$re:compile ".{1,60}"]] [= \$t ${flat}] '
	for walker in [false, true] {
		base := rs_allocated_on(pre + '[\$str:length \$t]]', walker)
		tail := rs_allocated_on(pre + '[\$str:length [\$jt \$rx \$t]]]', walker) - base
		assert tail < text + 65536, 'walker ${walker}: a def joining find-all-text of `.{1,60}` (${rs_lines} lines) in its tail allocated ${tail} B for a ${text - 1} B text'
		let := rs_allocated_on(pre + '[\$jl \$rx \$t]]', walker) - base
		assert let < text + 65536, 'walker ${walker}: the same under a [?let] in a def allocated ${let} B'
	}
}

// reverse written in place over replace, and translate by position written in
// place over that reverse (strings.md §3.6, reverse-complement's `reversed`),
// read the new text replace made in its own buffer: each answer is the one over
// the bound values — the text, the err, the refusal — compiled and on the
// walker, and no binding, literal or argument the text was made from changes
// (a replace that replaced nothing answers its subject, which is never written).
fn test_reverse_and_translate_over_a_replace_in_place_answer_as_over_the_bound_values() {
	cxb := testenv.cx_bin()
	defs := '[?def rr (\$s \$f \$t) [\$str:reverse [\$str:replace \$s \$f \$t]]] ' +
		'[?def rt (\$s \$f \$t \$x \$y) [\$str:translate [\$str:reverse [\$str:replace \$s \$f \$t]] \$x \$y]] ' +
		'[?def rm (\$s \$f \$t \$m) [\$str:translate [\$str:reverse [\$str:replace \$s \$f \$t]] \$m]] ' +
		'[?def br (\$s \$f \$t) [?let [= \$u [\$str:replace \$s \$f \$t]] [= \$v [\$str:reverse \$u]] \$v]] ' +
		'[?def bt (\$s \$f \$t \$x \$y) [?let [= \$u [\$str:replace \$s \$f \$t]] [= \$v [\$str:reverse \$u]] [\$str:translate \$v \$x \$y]]] ' +
		'[?def bm (\$s \$f \$t \$m) [?let [= \$u [\$str:replace \$s \$f \$t]] [= \$v [\$str:reverse \$u]] [\$str:translate \$v \$m]]] ' +
		'[?def kt (\$s \$f \$t \$x \$y) [?let [= \$a [\$rt \$s \$f \$t \$x \$y]] [= \$b [\$rt \$s \$f \$t \$x \$y]] [\$concat \$a "|" \$b "|" \$s]]] ' +
		'[?def kb (\$s \$f \$t \$x \$y) [?let [= \$a [\$bt \$s \$f \$t \$x \$y]] [\$concat \$a "|" \$a "|" \$s]]] '
	// [subject, from, to, translate's from, translate's to]
	cases := [
		['"AC\\nGT\\nTTa"', '"\\n"', "''", "'ACGTacgt'", "'TGCAtgca'"],
		['"ACGT"', '"\\n"', "''", "'ACGT'", "'TGCA'"],
		['"GATTACA"', "''", "'x'", "'AT'", "'TA'"],
		['"a\\r\\nb\\nc"', '"\\n"', "''", "'ab'", "'ba'"],
		['"é\\nab\\n"', '"\\n"', "''", "'ab'", "'ba'"],
		['"ab\\ncd"', '"\\n"', "'é'", "'abcd'", "'dcba'"],
		['"ab\\ncd"', '"\\n"', "''", "'a'", "'é'"],
		['"ab\\ncd"', '"\\n"', "''", "'ab'", "'c'"],
		['"aab\\n"', '"\\n"', "''", "'aa'", "'xy'"],
		['"ab\\n"', '"\\n"', "''", '7', "'c'"],
		['"ab\\n"', '"\\n"', "''", "'a'", '7'],
		['7', '"\\n"', "''", "'a'", "'b'"],
		['"ab\\n"', '7', "''", "'a'", "'b'"],
		['""', '"\\n"', "''", "'a'", "'b'"],
		['"\\n\\n"', '"\\n"', "''", "'a'", "'b'"],
		['"xyxy"', '"y"', "'zz'", "'xz'", "'XZ'"],
	]
	for walker in [false, true] {
		for cs in cases {
			r3 := '${cs[0]} ${cs[1]} ${cs[2]}'
			r5 := '${r3} ${cs[3]} ${cs[4]}'
			rr := rs_first_on(walker, cxb, defs + '[\$rr ${r3}]')
			br := rs_first_on(walker, cxb, defs + '[\$br ${r3}]')
			assert rr == br, 'walker ${walker}: reverse over replace in place of ${r3}: ${rr} against the bound value: ${br}'
			rt := rs_first_on(walker, cxb, defs + '[\$rt ${r5}]')
			bt := rs_first_on(walker, cxb, defs + '[\$bt ${r5}]')
			assert rt == bt, 'walker ${walker}: translate over it in place of ${r5}: ${rt} against the bound value: ${bt}'
			kt := rs_first_on(walker, cxb, defs + '[\$kt ${r5}]')
			kb := rs_first_on(walker, cxb, defs + '[\$kb ${r5}]')
			assert kt == kb, 'walker ${walker}: twice over one binding, ${r5}: ${kt} against ${kb}'
			rm := rs_first_on(walker, cxb, defs + '[\$rm ${r3} {a: "b", b: ""}]')
			bm := rs_first_on(walker, cxb, defs + '[\$bm ${r3} {a: "b", b: ""}]')
			assert rm == bm, 'walker ${walker}: translate by map over it in place of ${r3}: ${rm} against ${bm}'
		}
		// a literal subject is read again at the next call: never written
		lit := '[?def lt () [\$str:translate [\$str:reverse [\$str:replace "GATC" "x" "y"]] \'GATC\' \'CTAG\']] '
		assert rs_first_on(walker, cxb, lit + '[\$concat [\$lt] "|" [\$lt]]') == "'GATC|GATC'"
		assert rs_first_on(walker, cxb, defs + '[\$rt "AAC\\nG" "\\n" \'\' \'ACGT\' \'TGCA\']') == 'CGTT'
	}
}

// translate written in place with literal F and T over reverse over replace
// (reverse-complement's `reversed`: strings.md §3.6) answers as over the bound
// values, compiled and on the walker: texts of odd and even length, empty and
// one byte, a CR or a byte of 0x80 or more in the text, F with a repeated
// letter (the first position wins), F and T of unequal length or not ASCII,
// a replace that replaced nothing, and a `translate` that is not the strings
// one — whose argument is the reversed text.
fn test_translate_by_literals_over_reverse_in_place_answers_as_over_the_bound_values() {
	cxb := testenv.cx_bin()
	// [subject, from, to, translate's F literal, translate's T literal]
	cases := [
		['"AC\\nGT\\nTTa"', '"\\n"', "''", "'ACGTacgt'", "'TGCAtgca'"],
		['"ACGTA"', '"\\n"', "''", "'ACGT'", "'TGCA'"],
		['"ACGT\\n"', '"\\n"', "''", "'ACGT'", "'TGCA'"],
		['"A\\n"', '"\\n"', "''", "'A'", "'T'"],
		['"\\n"', '"\\n"', "''", "'A'", "'T'"],
		['"GATTACA"', '"x"', "'y'", "'AT'", "'TA'"],
		['"GATTACA"', '"T"', "'TT'", "'AAT'", "'xyz'"],
		['"a\\r\\nb\\nc"', '"\\n"', "''", "'ab'", "'ba'"],
		['"é\\nab\\n"', '"\\n"', "''", "'ab'", "'ba'"],
		['"ab\\ncd"', '"\\n"', "'é'", "'abcd'", "'dcba'"],
		['"ab\\ncd"', '"\\n"', "''", "'a'", "'é'"],
		['"ab\\ncd"', '"\\n"', "''", "'ab'", "'c'"],
		['"abcd\\nefg"', '"\\n"', "''", "'abcdefg'", "'GFEDCBA'"],
	]
	for walker in [false, true] {
		for cs in cases {
			r3 := '${cs[0]} ${cs[1]} ${cs[2]}'
			lit := '[\$str:translate [\$str:reverse [\$str:replace ${r3}]] ${cs[3]} ${cs[4]}]'
			bound := '[?let [= \$u [\$str:replace ${r3}]] [= \$v [\$str:reverse \$u]] [\$str:translate \$v ${cs[3]} ${cs[4]}]]'
			got := rs_first_on(walker, cxb, '[?def f () ${lit}] [\$concat [\$f] "|" [\$f]]')
			want := rs_first_on(walker, cxb, '[?def f () ${bound}] [\$concat [\$f] "|" [\$f]]')
			assert got == want, 'walker ${walker}: translate by literals over reverse over replace in place of ${r3} ${cs[3]} ${cs[4]}: ${got} against the bound values: ${want}'
		}
		// a translate that is not the strings one reads the reversed text
		own := '[?def translate (\$s \$a \$b) [\$concat \$s \$a \$b]] [?def f () [\$translate [\$str:reverse [\$str:replace "ACG\\nT" "\\n" \'\']] \'AC\' \'TG\']] '
		assert rs_first_on(walker, cxb, own + '[\$f]') == 'TGCAACTG'
		assert rs_first_on(walker, cxb, '[?def f () [\$str:translate [\$str:reverse [\$str:replace "AAC\\nGT" "\\n" \'\']] \'ACGT\' \'TGCA\']] [\$f]') == 'ACGTT'
	}
}

// The same in place, compiled: replace's new text is the one buffer the three
// calls write (before, reverse and translate each wrote another of its length);
// replace's buffer is made the subject's length, newlines included. The base
// run calls both defs over a two-byte text: a def compiles at its first call,
// and what its compile allocates (the compiled tree, its slots and seed
// fields — cx-private#1934's lever 7 added a few bytes and the bound, the
// text + 64 KB, had none to spare) is the def's cost, not the text's.
fn test_reverse_and_translate_over_a_replace_in_place_write_one_buffer() {
	text := i64(61 * rs_lines)
	defs := '[?def rc (\$t) [\$str:length [\$str:translate [\$str:reverse [\$str:replace \$t "\\n" \'\']] \'ACGTacgt\' \'TGCAtgca\']]] ' +
		'[?def rv (\$t) [\$str:length [\$str:reverse [\$str:replace \$t "\\n" \'\']]]] '
	pre := defs + '[?let [= \$t ${rs_mk}] '
	base := rs_allocated_on(pre + '[+ [\$rv "a\\n"] [\$rc "a\\n"] [\$str:length \$t]]]', false)
	rv := rs_allocated_on(pre + '[\$rv \$t]]', false) - base
	assert rv < text + 65536, 'reverse over replace in place of a ${text} B text allocated ${rv} B'
	rc := rs_allocated_on(pre + '[\$rc \$t]]', false) - base
	assert rc < text + 65536, 'translate over reverse over replace in place of a ${text} B text allocated ${rc} B'
}

// replace written in place over `[$re:group M I]` under reverse (and translate
// over that reverse), reverse-complement's `reversed` (strings.md §3.6, re.md
// §4.3), reads the group's text in the subject the match was made over: each
// answer is the one over the bound values — the text, the err, the refusal —
// compiled and on the walker (a group out of range, a group that took no part,
// a value that is not a match, a replace that replaced nothing, a non-ASCII
// text), and the match, its group and the subject read after are unchanged.
fn test_a_replace_over_a_group_in_place_answers_as_over_the_bound_values() {
	cxb := testenv.cx_bin()
	defs := '[?def gr (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [\$str:reverse [\$str:replace [\$re:group \$m \$i] \$f \$t]]]] ' +
		'[?def gt (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$m \$i] \$f \$t]] \'ACGT\' \'TGCA\']]] ' +
		'[?def br (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [= \$g [\$re:group \$m \$i]] [= \$u [\$str:replace \$g \$f \$t]] [\$str:reverse \$u]]] ' +
		'[?def bt (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [= \$g [\$re:group \$m \$i]] [= \$u [\$str:replace \$g \$f \$t]] [\$str:translate [\$str:reverse \$u] \'ACGT\' \'TGCA\']]] ' +
		'[?def kg (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [= \$a [\$str:reverse [\$str:replace [\$re:group \$m \$i] \$f \$t]]] [= \$b [\$str:reverse [\$str:replace [\$re:group \$m \$i] \$f \$t]]] [\$concat \$a "|" \$b "|" [\$re:group \$m \$i] "|" \$s]]] ' +
		'[?def kb (\$rx \$s \$i \$f \$t) [?let [= \$m [\$re:find \$rx \$s]] [= \$g [\$re:group \$m \$i]] [= \$a [\$str:reverse [\$str:replace \$g \$f \$t]]] [\$concat \$a "|" \$a "|" \$g "|" \$s]]] ' +
		'[?def gx (\$m \$i) [\$str:reverse [\$str:replace [\$re:group \$m \$i] "\\n" \'\']]] ' +
		'[?def bx (\$m \$i) [?let [= \$g [\$re:group \$m \$i]] [\$str:reverse [\$str:replace \$g "\\n" \'\']]]] '
	fa := '[\$re:compile "(>[^\\n]*)\\n([^>]*)"]'
	// [pattern, subject, group, from, to]
	cases := [
		[fa, '">ONE x\\nAC\\nGT\\nTTa\\n>TWO\\nGG"', '2', '"\\n"', "''"],
		[fa, '">ONE x\\nAC\\nGT\\nTTa\\n>TWO\\nGG"', '1', '"\\n"', "''"],
		[fa, '">ONE x\\nAC\\nGT\\nTTa\\n>TWO\\nGG"', '0', '"\\n"', "''"],
		[fa, '">h\\nACGT"', '2', '"\\n"', "''"],
		[fa, '">h\\n"', '2', '"\\n"', "''"],
		[fa, '">h\\nAé\\nC"', '2', '"\\n"', "''"],
		[fa, '">h\\nA\\r\\nC"', '2', '"\\n"', "''"],
		[fa, '">h\\nAC\\nGT"', '2', '"\\n"', "'é'"],
		[fa, '">h\\nAC\\nGT"', '3', '"\\n"', "''"],
		[fa, '">h\\nAC\\nGT"', '-1', '"\\n"', "''"],
		[fa, '">h\\nAC\\nGT"', '"2"', '"\\n"', "''"],
		[fa, '">h\\nAC\\nGT"', '2', '7', "''"],
		[fa, '">h\\nAC\\nGT"', '2', '"\\n"', '7'],
		['[\$re:compile "(a)|(b)"]', '"xbx"', '1', '"\\n"', "''"],
		['[\$re:compile "(a)|(b)"]', '"xbx"', '2', '"b"', "'GA'"],
		['[\$re:compile "q"]', '"xyz"', '0', '"\\n"', "''"],
	]
	for walker in [false, true] {
		for cs in cases {
			args := '${cs[0]} ${cs[1]} ${cs[2]} ${cs[3]} ${cs[4]}'
			got := rs_first_on(walker, cxb, defs + '[\$gr ${args}]')
			want := rs_first_on(walker, cxb, defs + '[\$br ${args}]')
			assert got == want, 'walker ${walker}: reverse over replace over a group in place, ${args}: ${got} against the bound values: ${want}'
			gt := rs_first_on(walker, cxb, defs + '[\$gt ${args}]')
			bt := rs_first_on(walker, cxb, defs + '[\$bt ${args}]')
			assert gt == bt, 'walker ${walker}: translate over it, ${args}: ${gt} against ${bt}'
			kg := rs_first_on(walker, cxb, defs + '[\$kg ${args}]')
			kb := rs_first_on(walker, cxb, defs + '[\$kb ${args}]')
			assert kg == kb, 'walker ${walker}: twice over one match, the group and the subject after, ${args}: ${kg} against ${kb}'
		}
		for m in ['7', '"x"', '[err code=p message=q]', '{a: 1}'] {
			got := rs_first_on(walker, cxb, defs + '[\$gx ${m} 0]')
			want := rs_first_on(walker, cxb, defs + '[\$bx ${m} 0]')
			assert got == want, 'walker ${walker}: a group of ${m}: ${got} against ${want}'
		}
		assert rs_first_on(walker, cxb, defs + '[\$gt ${fa} ">h\\nAAC\\nG" 2 "\\n" \'\']') == 'CGTT'
	}
}

// The same in place, compiled: replace reads the group's text in the subject,
// so the one buffer written is replace's new text (before, the group's text
// was first copied out of the subject, a buffer of its length).
fn test_a_replace_over_a_group_in_place_writes_one_buffer() {
	text := i64(61 * rs_lines)
	defs := '[?def rg (\$m) [\$str:length [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$m 2] "\\n" \'\']] \'ACGTacgt\' \'TGCAtgca\']]] '
	pre := defs + '[?let [= \$t [\$concat ">h\\n" ${rs_mk}]] [= \$m [\$re:find [\$re:compile "(>[^\\n]*)\\n([^>]*)"] \$t]] '
	base := rs_allocated_on(pre + '[\$str:length [\$re:group \$m 1]]]', false)
	got := rs_allocated_on(pre + '[\$rg \$m]]', false) - base
	// 128 KB for the def's compile and the calls' resolution: a copy of the group is
	// another text's length (10 MB)
	assert got < text + 131072, 'translate over reverse over replace over a group in place of a ${text} B text allocated ${got} B'
}

// A join over find-all-text written in place as an argument of $concat in a
// def's body that runs compiled (strings.md §3.5, reverse-complement's
// `reversed`) is that concat's one reader: each answer is the one over the
// bound values — the text, the err, the refusal — whatever the other
// arguments are (strings, an int, an err, a refusal of the join), each
// argument evaluated once, in order.
fn test_a_concat_over_a_join_of_find_all_text_answers_as_over_the_bound_values() {
	cxb := testenv.cx_bin()
	defs := '[?def cj (\$h \$rx \$s \$sep \$z) [\$concat \$h "\\n" [\$str:join [\$re:find-all-text \$rx \$s] \$sep] \$z]] ' +
		'[?def cf (\$rx \$s \$sep) [\$concat [\$str:join [\$re:find-all-text \$rx \$s] \$sep] "."]] ' +
		'[?def bj (\$h \$rx \$s \$sep \$z) [?let [= \$t [\$re:find-all-text \$rx \$s]] [= \$u [\$str:join \$t \$sep]] [\$concat \$h "\\n" \$u \$z]]] ' +
		'[?def bf (\$rx \$s \$sep) [?let [= \$t [\$re:find-all-text \$rx \$s]] [= \$u [\$str:join \$t \$sep]] [\$concat \$u "."]]] ' +
		'[?def kj (\$h \$rx \$s) [?let [= \$a [\$cj \$h \$rx \$s "\\n" "!"]] [= \$b [\$cj \$h \$rx \$s "\\n" "!"]] [\$concat \$a "|" \$b "|" \$s "|" \$h]]] ' +
		'[?def kb (\$h \$rx \$s) [?let [= \$a [\$bj \$h \$rx \$s "\\n" "!"]] [\$concat \$a "|" \$a "|" \$s "|" \$h]]] '
	// [head, pattern, subject, separator, tail]
	cases := [
		['">one"', '[\$re:compile ".{1,3}"]', '"abcdefg\\n\\nhi\\r\\njk\\n"', '"\\n"', '"\\n"'],
		['">x"', '[\$re:compile ".{1,2}"]', '"aé€b\\ncdé"', "'-'", '"\\n"'],
		['""', '[\$re:compile ".{1,2}"]', '""', "','", '""'],
		['">e"', '[\$re:compile "q"]', '"xyz"', "','", '"\\n"'],
		['"h"', '[\$re:compile "[^\\n]+"]', '"ab\\ncd\\n\\nef"', '"\\n"', "'é'"],
		['"h"', '[\$re:compile "a*"]', '"baab"', "'|'", '"."'],
		['7', '[\$re:compile ".{1,3}"]', '"abcd"', "','", '"\\n"'],
		['"h"', '[\$re:compile ".{1,3}"]', '"abcd"', "','", '8'],
		['"h"', '[\$re:compile ".{1,3}"]', '"abcd"', "','", '[err code=x message=y]'],
		['[err code=p message=q]', '[\$re:compile ".{1,3}"]', '"abcd"', "','", '"t"'],
		['"h"', '[\$re:compile "b"]', '"abc"', '5', '"t"'],
		['"h"', '[\$re:compile "b"]', '7', "','", '"t"'],
		['"h"', '"b"', '"abc"', "','", '"t"'],
		['"h"', '[\$re:compile-with-flags "x|y+" {"max-match-bytes": 2}]', '"xyyyy"', "','", '"t"'],
		['"h"', '[\$re:compile-with-flags ".{1,3}" {"dotall": true}]', '"ab\\ncdef"', "','", '"t"'],
		['{a: 1}', '[\$re:compile ".{1,3}"]', '"abcd"', "','", '"t"'],
	]
	for walker in [false, true] {
		for cs in cases {
			args := '${cs[0]} ${cs[1]} ${cs[2]} ${cs[3]} ${cs[4]}'
			got := rs_first_on(walker, cxb, defs + '[\$cj ${args}]')
			want := rs_first_on(walker, cxb, defs + '[\$bj ${args}]')
			assert got == want, 'walker ${walker}: a concat over a join of find-all-text in place, ${args}: ${got} against the bound values: ${want}'
			r3 := '${cs[1]} ${cs[2]} ${cs[3]}'
			gf := rs_first_on(walker, cxb, defs + '[\$cf ${r3}]')
			wf := rs_first_on(walker, cxb, defs + '[\$bf ${r3}]')
			assert gf == wf, 'walker ${walker}: the join first, ${r3}: ${gf} against ${wf}'
			h3 := '${cs[0]} ${cs[1]} ${cs[2]}'
			gk := rs_first_on(walker, cxb, defs + '[\$kj ${h3}]')
			wk := rs_first_on(walker, cxb, defs + '[\$kb ${h3}]')
			assert gk == wk, 'walker ${walker}: twice over the same bindings, ${h3}: ${gk} against ${wk}'
		}
		assert rs_first_on(walker, cxb, defs + '[\$cf [\$re:compile ".{1,2}"] "abcde" \'-\']') == "'ab-cd-e.'"
	}
}

// The same in place, compiled: the head, the matches' texts and the tail are
// written into the concat's one buffer (before, the join wrote one of the
// joined text's length and the concat another).
fn test_a_concat_over_a_join_of_find_all_text_writes_one_buffer() {
	text := i64(61 * rs_lines)
	flat := '[\$str:replace ${rs_mk} "\\n" \'\']'
	defs := '[?def cj (\$rx \$t) [\$str:length [\$concat ">h" "\\n" [\$str:join [\$re:find-all-text \$rx \$t] "\\n"] "\\n"]]] '
	pre := defs + '[?let [= \$rx [\$re:compile ".{1,60}"]] [= \$t ${flat}] '
	base := rs_allocated_on(pre + '[\$str:length \$t]]', false)
	got := rs_allocated_on(pre + '[\$cj \$rx \$t]]', false) - base
	assert got < text + 65536, 'a concat over a join of find-all-text of `.{1,60}` (${rs_lines} lines) in place allocated ${got} B for a ${text + 3} B text'
}

// A [?let] whose one binding is translate over reverse over replace over a
// group in place, read once in its body as the subject of a join over
// find-all-text in place under $concat (reverse-complement's `reversed`;
// strings.md §3.6): each answer is the one over the bound values — the text,
// the err, the refusal — whatever the header, the pattern, the separator and
// the subject are, and a binding read twice is never written.
fn test_a_concat_over_a_let_bound_fresh_text_answers_as_over_the_bound_values() {
	cxb := testenv.cx_bin()
	tr := '[\$str:translate [\$str:reverse [\$str:replace [\$re:group \$m 2] "\\n" \'\']] \'ACGT\' \'TGCA\']'
	defs := '[?def lc (\$m \$rx \$sep) [?let [= \$l ${tr}] [\$concat [\$re:group \$m 1] "\\n" [\$str:join [\$re:find-all-text \$rx \$l] \$sep] "\\n"]]] ' +
		'[?def lb (\$m \$rx \$sep) [?let [= \$l ${tr}] [= \$u [\$re:find-all-text \$rx \$l]] [= \$j [\$str:join \$u \$sep]] [\$concat [\$re:group \$m 1] "\\n" \$j "\\n"]]] ' +
		'[?def l2 (\$m \$rx \$sep) [?let [= \$l ${tr}] [\$concat \$l "\\n" [\$str:join [\$re:find-all-text \$rx \$l] \$sep] "\\n"]]] ' +
		'[?def b2 (\$m \$rx \$sep) [?let [= \$l ${tr}] [= \$j [\$str:join [\$re:find-all-text \$rx \$l] \$sep]] [\$concat \$l "\\n" \$j "\\n"]]] ' +
		'[?def lk (\$m \$rx \$sep) [?let [= \$a [\$lc \$m \$rx \$sep]] [= \$b [\$lc \$m \$rx \$sep]] [\$concat \$a "|" \$b "|" [\$re:group \$m 2]]]] ' +
		'[?def bk (\$m \$rx \$sep) [?let [= \$a [\$lb \$m \$rx \$sep]] [\$concat \$a "|" \$a "|" [\$re:group \$m 2]]]] '
	fa := '[\$re:compile "(>[^\\n]*)\\n([^>]*)"]'
	l3 := '[\$re:compile ".{1,3}"]'
	long := '[\$concat ">" [\$str:repeat "h" 5000] "\\nACGTA\\nCG\\n"]'
	// [subject, pattern, separator]
	cases := [
		['">ONE x\\nACG\\nTTA\\nGG\\n>TWO\\nGG"', l3, '"\\n"'],
		['">ONE x\\nACG\\nTTA\\nGG\\n>TWO\\nGG"', l3, "''"],
		['">ONE x\\nACG\\nTTA\\nGG\\n>TWO\\nGG"', l3, "'--'"],
		['">h\\nACGTACGTAC\\nACGTACGTAC"', '[\$re:compile ".{1,60}"]', '"\\n"'],
		['">h\\nACGTACGTAC\\nACGTACGTAC"', '[\$re:compile ".{1,1}"]', '"\\n"'],
		['">h\\nACGT"', l3, '"\\n"'],
		['">h\\n"', l3, '"\\n"'],
		['">h\\n\\n\\n"', l3, '"\\n"'],
		['">h\\nAé\\nCGT"', l3, '"\\n"'],
		['">h\\nA\\r\\nCGT"', l3, '"\\n"'],
		['">h\\nACGT\\nAC"', '[\$re:compile "[^\\n]+"]', '"\\n"'],
		['">h\\nACGT\\nAC"', '[\$re:compile "a*"]', "'|'"],
		['">h\\nACGT\\nAC"', '[\$re:compile-with-flags ".{1,3}" {"dotall": true}]', "','"],
		['">h\\nACGT\\nAC"', '[\$re:compile-with-flags "x|C+" {"max-match-bytes": 1}]', "','"],
		['">h\\nACGT\\nAC"', l3, '5'],
		['">h\\nACGT\\nAC"', '"b"', "','"],
		['"xyz"', l3, '"\\n"'],
		[long, l3, '"\\n"'],
		[long, '[\$re:compile ".{1,2}"]', "'---'"],
	]
	for walker in [false, true] {
		for cs in cases {
			args := '[\$re:find ${fa} ${cs[0]}] ${cs[1]} ${cs[2]}'
			got := rs_first_on(walker, cxb, defs + '[\$lc ${args}]')
			want := rs_first_on(walker, cxb, defs + '[\$lb ${args}]')
			assert got == want, 'walker ${walker}: a concat over a let-bound text in place, ${args}: ${got} against the bound values: ${want}'
			g2 := rs_first_on(walker, cxb, defs + '[\$l2 ${args}]')
			w2 := rs_first_on(walker, cxb, defs + '[\$b2 ${args}]')
			assert g2 == w2, 'walker ${walker}: the binding read twice, ${args}: ${g2} against ${w2}'
			gk := rs_first_on(walker, cxb, defs + '[\$lk ${args}]')
			wk := rs_first_on(walker, cxb, defs + '[\$bk ${args}]')
			assert gk == wk, 'walker ${walker}: twice over one match, the group after, ${args}: ${gk} against ${wk}'
		}
		assert rs_first_on(walker, cxb, defs + '[\$lc [\$re:find ${fa} ">h x\\nAAC\\nGTT\\nA"] ${l3} "\\n"]') == "'>h x\\nTAA\\nCGT\\nT\\n'"
	}
}

// The same in place, compiled: the concat's answer is written in the buffer
// replace made for the binding (its texts moved toward its end), so the one
// buffer written is that one (before, the concat wrote another of the
// answer's length).
fn test_a_concat_over_a_let_bound_fresh_text_writes_one_buffer() {
	text := i64(61 * rs_lines)
	tr := '[\$str:translate [\$str:reverse [\$str:replace [\$re:group \$m 2] "\\n" \'\']] \'ACGTacgt\' \'TGCAtgca\']'
	defs := '[?def lc (\$m \$rx) [\$str:length [?let [= \$l ${tr}] [\$concat [\$re:group \$m 1] "\\n" [\$str:join [\$re:find-all-text \$rx \$l] "\\n"] "\\n"]]]] '
	pre := defs + '[?let [= \$rx [\$re:compile ".{1,60}"]] [= \$t [\$concat ">h\\n" ${rs_mk}]] [= \$m [\$re:find [\$re:compile "(>[^\\n]*)\\n([^>]*)"] \$t]] '
	base := rs_allocated_on(pre + '[\$str:length [\$re:group \$m 1]]]', false)
	got := rs_allocated_on(pre + '[\$lc \$m \$rx]]', false) - base
	// 128 KB for the def's compile and the calls' resolution: the concat's own
	// buffer is another text's length (10 MB)
	assert got < text + 131072, 'a concat over a let-bound translate over reverse over replace over a group of a ${text} B text allocated ${got} B'
}

// The same let when the pattern is a name a [?const] binds, as
// reverse-complement's `line` is (strings.md §3.6): a constant read in the
// body reads no binding of the let, so the answer is the one over the bound
// values and the concat still writes it in the binding's own buffer.
fn test_a_concat_over_a_let_bound_fresh_text_beside_a_const_pattern_writes_one_buffer() {
	cxb := testenv.cx_bin()
	tr := '[\$str:translate [\$str:reverse [\$str:replace [\$re:group \$m 2] "\\n" \'\']] \'ACGTacgt\' \'TGCAtgca\']'
	defs := '[?const lx [\$re:compile ".{1,60}"]] ' +
		'[?def lq (\$m) [?let [= \$l ${tr}] [\$concat [\$re:group \$m 1] "\\n" [\$str:join [\$re:find-all-text \$lx \$l] "\\n"] "\\n"]]] ' +
		'[?def lqb (\$m) [?let [= \$l ${tr}] [= \$j [\$str:join [\$re:find-all-text \$lx \$l] "\\n"]] [\$concat [\$re:group \$m 1] "\\n" \$j "\\n"]]] '
	fa := '[\$re:compile "(>[^\\n]*)\\n([^>]*)"]'
	for walker in [false, true] {
		for subj in ['">ONE x\\nACG\\nTTA\\nGG\\n>TWO\\nGG"', '">h\\nAé\\nCGT"', '">h\\n"'] {
			got := rs_first_on(walker, cxb, defs + '[\$lq [\$re:find ${fa} ${subj}]]')
			want := rs_first_on(walker, cxb, defs + '[\$lqb [\$re:find ${fa} ${subj}]]')
			assert got == want, 'walker ${walker}: a concat over a let-bound text beside a const pattern, ${subj}: ${got} against the bound values: ${want}'
		}
	}
	text := i64(61 * rs_lines)
	pre := defs + '[?let [= \$t [\$concat ">h\\n" ${rs_mk}]] [= \$m [\$re:find ${fa} \$t]] '
	base := rs_allocated_on(pre + '[\$str:length [\$re:group \$m 1]]]', false)
	got := rs_allocated_on(pre + '[\$str:length [\$lq \$m]]]', false) - base
	// 128 KB for the def's compile and the calls' resolution: the concat's own
	// buffer is another text's length (10 MB)
	assert got < text + 131072, 'a concat over a let-bound translate over reverse over replace over a group of a ${text} B text, its pattern a const, allocated ${got} B'
}
