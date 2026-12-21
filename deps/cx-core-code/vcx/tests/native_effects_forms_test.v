module main

import os
import testenv

// native_effects_forms_test.v — two forms the store client's impure defs use
// beside their effect calls build natively (cx-private#2048, family B piece 3;
// the effects seam cx-private#2047 with its fix cx-private#2055).
//   1. A [?match] on a string over [case] arms (arm-cx.cx's op dispatches on
//      its row name this way). Its subject is a native string, never an err,
//      so the match catches nothing: it is not one of the design's catching
//      forms (§1 errors case (ii): [?match] on an err, [?else], an err test).
//   2. A [?to-sequence] over a [?for] comprehension (arm-cx.cx's load builds
//      every part this way): the comprehension's own sequence, in native code,
//      not a compiled-tree node (which the seam refuses beside an effect).
//   3. A [?for] over str:split's answer (arm-cx.cx's load reads its corpus
//      lines this way): str:split's [sequence string] answer is the
//      comprehension's source, so it cannot be read opaque (the narrowing of
//      cx-private#2055 for a call through the evaluator) — it is the strings
//      builtin's own call at a site whose answer always takes that shape.
//   4. A [?to-sequence [?for …]] yielding a `(…)` pair of native values
//      (arm-cx.cx's load yields each part's (hits, ns) this way): the pair is
//      never the empty sequence, so the comprehension pushes it whole as one
//      item, as the compiled tree's for_step does — native code.
// Each program is graded as native_effects_eff_test grades its own: the
// interpreter's lines; the training run of `cx build --native` answers the
// same; the built executable writes every line once in the walker's order,
// runs native functions with no bail, refusal or evaluator call, and passes
// the fail-on-fallback check (CX_NATIVE_STRICT=list, cx-private#2045) — a def
// left on the walker or the compiled tree is named there and exits 3.

const nef_grants = '--allow-env --allow-clock --allow-read --allow-write --allow-subprocess'

const nef_match_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?def op impure (\$row \$i)
  [?let [= \$t0 [\$time:monotonic-now]]
        [= \$h [?match \$row
                [case 'w' [?let [= \$x [\$env:write-line [?str \"w {\$i}\"]]] 1]]
                [case 'r' 2]
                [case 'p' 3]]]
        [= \$t1 [\$time:monotonic-now]]
    [+ \$h [?if [>= [- \$t1 \$t0] 0] [then 0] [else 100]]]]]
[?def run impure (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [+ [\$op 'w' \$i] [\$op 'r' \$i]]]]]]
[\$env:write-line [?str \"total {[\$run 6]}\"]]
"

const nef_toseq_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?def ld impure (\$n)
  [?let [= \$t0 [\$time:monotonic-now]]
        [= \$xs [?to-sequence [?for [in \$j [\$range 1 \$n]] [where [!= [% \$j 3] 0]] [yield [* \$j 2]]]]]
        [= \$w [\$env:write-line [?str \"ld {\$n} {[\$count \$xs]}\"]]]
        [= \$t1 [\$time:monotonic-now]]
    [+ [\$sum \$xs] [?if [>= [- \$t1 \$t0] 0] [then 0] [else 1000]]]]]
[?def run impure (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [\$ld [* \$i 3]]]]]]
[\$env:write-line [?str \"total {[\$run 5]}\"]]
"

const nef_split_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?lib 'cx-stdlib/strings' as=str]
[?def ld impure (\$n)
  [?let [= \$t0 [\$time:monotonic-now]]
        [= \$ls [?to-sequence [?for [in \$l [\$str:split [?str \"a{\$n}|b|{\$n}c||\"] \"|\"]] [where [!= \$l '']] [yield \$l]]]]
        [= \$w [\$env:write-line [?str \"ld {\$n} {[\$count \$ls]} {[\$nth \$ls 3]}\"]]]
        [= \$t1 [\$time:monotonic-now]]
    [+ [\$count \$ls] [?if [>= [- \$t1 \$t0] 0] [then 0] [else 1000]]]]]
[?def run impure (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [\$ld \$i]]]]]
[\$env:write-line [?str \"total {[\$run 4]}\"]]
"

const nef_pair_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?def ld impure (\$n)
  [?to-sequence [?for [in \$b [\$range 1 \$n]]
    [= \$t0 [\$time:monotonic-now]]
    [= \$w [\$env:write-line [?str \"b {\$b}\"]]]
    [= \$t1 [\$time:monotonic-now]]
    [yield ([* \$b 10], [- \$t1 \$t0])]]]]
[?let [= \$rs [\$ld 4]]
  [\$env:write-line [?str \"total {[\$count \$rs]} {[\$first [\$first \$rs]]} {[\$first [\$last \$rs]]}\"]]]
"

fn nef_lines(out string) []string {
	return out.split_into_lines().filter(!it.starts_with('cx-'))
}

// nef_grade builds PROGRAM natively and grades it against the interpreter;
// WANT_N is the interpreter's line count (the top level's value, null, is
// the last), TOTAL the line before it
fn nef_grade(tag string, program string, want_n int, total string) {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nef_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), program) or { panic(err) }
	env := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))}'
	walker := os.execute('${env} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${nef_grants} p.cx')
	assert walker.exit_code == 0, '${tag} walker: ${walker.output}'
	want := nef_lines(walker.output)
	assert want.len == want_n, '${tag} walker: ${walker.output}'
	assert want[want.len - 2] == total, '${tag} walker: ${walker.output}'
	emit := os.join_path(dir, 'emit')
	t := os.execute('${env} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} ${nef_grants} p.cx')
	assert t.exit_code == 0, '${tag} training: ${t.output}'
	assert nef_lines(t.output) == want, '${tag} training ${t.output} vs walker ${walker.output}'
	out := os.join_path(dir, 'out')
	b := os.execute('${env} ${os.quoted_path(cx)} build --native ${nef_grants} p.cx -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, '${tag} build: ${b.output}'
	r := os.execute('${env} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	assert r.exit_code == 0, '${tag} built (strict): ${r.output}'
	rl := r.output.split_into_lines()
	falls := rl.filter(it.contains('crun bail') || it.contains('through the evaluator')
		|| it.contains('cx-native: refused') || it.contains('cx-native: bail')
		|| it.contains('cx-native: fell back at'))
	assert falls.len == 0, '${tag}: a def left native code: ${falls}'
	assert rl.any(it.starts_with('cx-native: ran ')), '${tag}: no native function ran: ${r.output}'
	assert nef_lines(r.output) == want, '${tag} built ${r.output} vs walker ${walker.output}'
}

fn test_a_string_match_beside_an_effect_call_runs_native() {
	// w 1 … w 6, then the total: 6 × (1 + 2)
	nef_grade('match', nef_match_program, 8, 'total 18')
}

fn test_a_to_sequence_comprehension_beside_an_effect_call_runs_native() {
	// ld N for N = 3, 6 … 15 (each with its count of j not divisible by 3),
	// then the total of the doubled sums
	nef_grade('toseq', nef_toseq_program, 7, 'total ${nef_toseq_total(5)}')
}

fn nef_toseq_total(n int) int {
	mut tot := 0
	for i in 1 .. n + 1 {
		for j in 1 .. i * 3 + 1 {
			if j % 3 != 0 {
				tot += j * 2
			}
		}
	}
	return tot
}

fn test_a_for_over_str_split_beside_an_effect_call_runs_native() {
	// ld N 3 Nc for N = 1 … 4 (the empty pieces dropped), then 4 × 3
	nef_grade('split', nef_split_program, 6, 'total 12')
}

fn test_a_comprehension_yielding_a_pair_beside_an_effect_call_runs_native() {
	// b 1 … b 4, then the pairs' count and the first and last pairs' first
	// items (each pair one item: not flattened)
	nef_grade('pair', nef_pair_program, 6, 'total 4 10 40')
}
