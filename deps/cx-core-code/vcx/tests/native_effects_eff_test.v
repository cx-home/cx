module main

import os
import testenv

// native_effects_eff_test.v — an impure def builds natively, and each effect
// it makes happens once per call (cx-private#2048, the effects design's
// 'eff' host site, cx-private#1934 issuecomment-6905965808 §1–§2). The
// program's three defs are impure: `step` reads the monotonic clock twice
// (int answers), an environment variable (a string) and writes a line (an
// absent answer), and calls `mk`, an impure def whose answer is a document
// (opaque, carried by index); `run` calls `step` in a loop. Each is called
// through the walker's own entries at an effect site, with the run guard
// lifted for that call alone.
// Three runs are graded against the interpreter's: the training run of
// `cx build --native` (CX_NATIVE=sync, CX_NATIVE_EMIT), which must sign the
// impure defs (`train sign state` for the two-parameter defs and for `run`),
// and the built executable, which must run native functions with no bail,
// no refusal and no call through the evaluator. Every written line appears
// exactly once and in the walker's order: a native run that bailed after an
// effect and was re-run on the walker would write a line twice (the design's
// Q1 (a): no re-run after an effect).

const eff_program = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?def mk impure (\$i \$tag) [\$cx:parse [?str \"[doc n={\$i} tag={\$tag} v={[\$env:var 'NEE_VAR']}]\"]]]
[?def step impure (\$i \$tag)
  [?let [= \$t0 [\$time:monotonic-now]]
        [= \$v [\$env:var 'NEE_VAR']]
        [= \$w [\$env:write-line [?str \"line {\$tag} {\$i} {\$v}\"]]]
        [= \$d [\$mk \$i \$tag]]
        [= \$t1 [\$time:monotonic-now]]
    [+ \$i [?if [>= [- \$t1 \$t0] 0] [then 1] [else 0]] [?if [= [\$string \$d@v] \$v] [then 1] [else 0]]]]]
[?def run impure (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [\$step \$i 'r']]]]]
[\$env:write-line [?str \"total {[\$run 12]}\"]]
"

const eff_grants = '--allow-env --allow-clock --allow-read --allow-write --allow-subprocess'

// native_signed: a training-run trace line that signs a def of N parameters —
// a pure def's sign after its first compiled answer (`train sign state`) or
// an impure def's after the walker's first call (`train sign impure state`,
// the effects seam, cx-private#2047)
fn native_signed(l string, n int) bool {
	return (l.contains('train sign state') || l.contains('train sign impure state'))
		&& l.ends_with('nparam ${n}')
}

// eff_lines: the program's own lines (the trace's cx- lines left out)
fn eff_lines(out string) []string {
	return out.split_into_lines().filter(!it.starts_with('cx-'))
}

fn test_an_impure_def_builds_natively_and_each_effect_happens_once() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nee_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'eff.cx')
	os.write_file(prog, eff_program) or { panic(err) }
	env := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} NEE_VAR=abc'
	walker := os.execute('${env} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${eff_grants} eff.cx')
	assert walker.exit_code == 0, walker.output
	want := eff_lines(walker.output)
	assert want.len == 14, walker.output
	assert want[0] == 'line r 1 abc', walker.output
	assert want[12] == 'total 102', walker.output
	// the training run: the impure defs sign, and the answers and lines are
	// the walker's, each line once
	emit := os.join_path(dir, 'emit')
	t := os.execute('${env} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} ${eff_grants} eff.cx')
	assert t.exit_code == 0, t.output
	tl := t.output.split_into_lines()
	assert tl.any(native_signed(it, 2)), 'step / mk (impure) never signed in the training run: ${t.output}'
	assert tl.any(native_signed(it, 1)), 'run (impure) never signed in the training run: ${t.output}'
	assert eff_lines(t.output) == want, 'training ${t.output} vs walker ${walker.output}'
	// the built executable: native functions run, nothing leaves native code
	out := os.join_path(dir, 'eff-out')
	b := os.execute('${env} ${os.quoted_path(cx)} build --native ${eff_grants} eff.cx -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	r := os.execute('${env} CX_NATIVE_TRACE=1 ${os.quoted_path(out)}')
	assert r.exit_code == 0, r.output
	rl := r.output.split_into_lines()
	falls := rl.filter(it.contains('crun bail') || it.contains('through the evaluator')
		|| it.contains('cx-native: refused') || it.contains('cx-native: bail'))
	assert falls.len == 0, 'an impure def left native code: ${falls}'
	assert rl.any(it.starts_with('cx-native: ran ')), 'no native function ran: ${r.output}'
	assert eff_lines(r.output) == want, 'built ${r.output} vs walker ${walker.output}'
}
