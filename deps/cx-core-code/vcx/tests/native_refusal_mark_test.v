module main

import os
import testenv

// native_refusal_mark_test.v — https://github.com/cx-home/cx-core-code/issues/473
// (slice S5): a warm process generated again every def an earlier process had
// refused, and every unit it had built. Only the host-bound refusal kept a mark
// in the native cache (#371 / #425, native_hostbound_refuse_test.v); a refusal
// at a node the subset does not take ('match_ on o', 'if_', 'for_ over o', a
// call it cannot type) was found again by generating the def in each process:
// connector 75 at 3,000 records made 12 generations a warm run, 10 of them
// refusals, about 6 M instructions each (+80 M over CX_NATIVE=0, bar +20 M).
//   a — two processes on one cache: the second makes no generation for the
//       refused def (its trace has no 'refused (o) at match_ on o' line and
//       names the kept mark), runs the same native units and answers the same
//   b — the mark is kept for the build and its switches: a process under
//       another CX_ switch set reads none and refuses the def again at
//       generation; a trace switch is not counted (a traced warm read reads
//       the marks of a run without the trace)
//   c — CX_NATIVE_REFMARK=0 is the off arm: no mark read
//   d — the host-bound mark is untouched: a host-bound def still reads its own
//   g — a refusal on a callee's answer keeps no mark (below)
//   h — a nameless body keys its mark by its place and tree (below)
//   f — a refusal that reads the callee keeps no mark (design-core473b 14:30
//       ET 12-17): f calls g, f is refused at 'call_d g' (g is
//       [idempotent]), g's text changes on the same cache (a plain pure
//       def), and the
//       next process generates f — f's own text is unchanged, so a mark of
//       the call_d reason would have refused it for good

const nrm_lib = "[?def kind-of scope=public (\$r) [?match \$r [case [ref] \"ref\"] [case [call] \"call\"] [case _ \"other\"]]]
[?def tally scope=public (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]
[?def digits-from scope=public pure [returns bool] (\$s::string \$i::int \$n::int)
  [?if [> \$i \$n] [then true]
    [else [?if [\$str-contains \"0123456789\" [\$str-slice \$s \$i \$i]]
            [then [\$digits-from \$s [+ \$i 1] \$n]]
            [else false]]]]]"

const nrm_main = "[?lib './nrm_lib.cx' as=m]
[?let [= \$big [?to-sequence [\$range 1 8000]]]
  ([\$m:tally \$big], [\$m:tally \$big], [\$m:tally \$big], [\$m:tally \$big],
   [?to-sequence [?for [in \$k [\$range 1 50]] [yield [\$m:kind-of [?if [= [% \$k 2] 0] [then [ref url='a']] [else [call url='b']]]]]]],
   [?to-sequence [?for [in \$k [\$range 1 300]] [yield [\$m:digits-from [?if [= [% \$k 7] 0] [then \"12a45\"] [else \"1234567890\"]] 1 [?if [= [% \$k 7] 0] [then 5] [else 10]]]]]])]"

fn nrm_run(env string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nrm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'nrm_lib.cx'), nrm_lib) or { panic(err) }
	path := os.join_path(dir, 'main.cx')
	os.write_file(path, nrm_main) or { panic(err) }
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

// nrm_env: a fresh cache of its own (TAG), native built at once and traced,
// the host-bound rule on as shipped (testenv turns it off for other tests)
fn nrm_env(tag string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nrm_home_${os.getpid()}_${tag}')
	os.mkdir_all(dir) or { panic(err) }
	return 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_HOSTBOUND=1'
}

fn nrm_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

// nrm_ran: the native units a run ran ('cx-native: ran <key>'), sorted
fn nrm_ran(out string) []string {
	mut r := out.split_into_lines().filter(it.starts_with('cx-native: ran ')).map(it.all_after('ran ').trim_space())
	r.sort()
	mut u := []string{}
	for k in r {
		if u.len == 0 || u.last() != k {
			u << k
		}
	}
	return u
}

fn nrm_count(out string, needle string) int {
	return out.split_into_lines().filter(it.contains(needle)).len
}

const nrm_refused = 'refused (o) at match_ on o'

fn test_a_a_second_process_does_not_generate_a_refused_def_again() {
	env := nrm_env('a') or { return }
	first := nrm_run(env)
	assert first.exit_code == 0, first.output
	assert first.output.contains(nrm_refused), 'a: the first run did not refuse kind-of at its match_: ${first.output}'
	assert first.output.contains('unit tally ops'), 'a: the first run did not generate tally: ${first.output}'
	second := nrm_run(env)
	assert second.exit_code == 0, second.output
	println('nrm a: first run ${nrm_count(first.output, ') at ')} refusals at generation, ${nrm_count(first.output,
		'cx-native: unit ')} unit texts; second run ${nrm_count(second.output, ') at ')} and ${nrm_count(second.output,
		'cx-native: unit ')}')
	assert !second.output.contains(nrm_refused), 'a: the second run generated kind-of again and refused it: ${second.output}'
	assert second.output.contains("refused kind-of/1: kept (the cache's mark)"), 'a: the second run does not name the kept refusal: ${second.output}'
	assert nrm_ran(second.output) == nrm_ran(first.output), 'a: the second run ran other native units: ${nrm_ran(second.output)} vs ${nrm_ran(first.output)}'
	assert nrm_answer(second.output) == nrm_answer(first.output), 'a: second ${nrm_answer(second.output)} vs first ${nrm_answer(first.output)}'
}

fn test_b_the_mark_is_kept_for_the_switches_it_was_written_under() {
	env := nrm_env('b') or { return }
	first := nrm_run(env)
	assert first.exit_code == 0, first.output
	assert first.output.contains(nrm_refused), 'b: the first run did not refuse kind-of: ${first.output}'
	// another switch set (as another build): the mark is not read
	other := nrm_run('${env} CX_NATIVE_REFMARK_PROBE=1')
	assert other.exit_code == 0, other.output
	assert other.output.contains(nrm_refused), 'b: a run under another switch set read the mark: ${other.output}'
	assert nrm_ran(other.output) == nrm_ran(first.output), 'b: ran ${nrm_ran(other.output)} vs ${nrm_ran(first.output)}'
	// a profile switch is not counted: the mark is read
	prof := nrm_run('${env} CX_NATIVE_CALL_PROF=1')
	assert prof.exit_code == 0, prof.output
	assert !prof.output.contains(nrm_refused), 'b: a run with a profile switch on did not read the mark: ${prof.output}'
}

fn test_c_cx_native_refmark_0_reads_no_mark() {
	env := nrm_env('c') or { return }
	first := nrm_run(env)
	assert first.exit_code == 0, first.output
	off := nrm_run('${env} CX_NATIVE_REFMARK=0')
	assert off.exit_code == 0, off.output
	assert off.output.contains(nrm_refused), 'c: CX_NATIVE_REFMARK=0 read the mark: ${off.output}'
	assert nrm_answer(off.output) == nrm_answer(first.output)
}

fn test_d_the_host_bound_mark_is_read_as_before() {
	env := nrm_env('d') or { return }
	first := nrm_run(env)
	assert first.exit_code == 0, first.output
	second := nrm_run(env)
	assert second.exit_code == 0, second.output
	assert second.output.contains("refused digits-from/3: host-bound (the cache's mark)"), 'd: the host-bound mark was not read: ${second.output}\n--- first run:\n${first.output}'
	assert !second.output.contains('unit digits-from ops'), 'd: digits-from was generated again: ${second.output}'
}

const nrm_f_main = "[?lib './nrm_g.cx' as=m]
[?to-sequence [?for [in \$k [\$range 1 60]] [yield [\$m:f \$k]]]]"

// nrm_f_def: f's text, the same in both processes (g's changes beside it)
const nrm_f_def = "[?def f scope=public pure (\$x::int) [+ [\$g \$x] 1]]"

fn nrm_run_g(env string, g string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nrm_g_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'nrm_g.cx'), g) or { panic(err) }
	path := os.join_path(dir, 'main.cx')
	os.write_file(path, nrm_f_main) or { panic(err) }
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

fn test_f_a_refusal_at_a_callee_keeps_no_mark() {
	env := nrm_env('f') or { return }
	first := nrm_run_g(env, '${nrm_f_def}\n[?def g scope=public pure [idempotent] (\$x::int) [* \$x 2]]')
	assert first.exit_code == 0, first.output
	assert first.output.contains(') at call_d g'), 'f: the first run did not refuse f at its call of g: ${first.output}'
	second := nrm_run_g(env, '${nrm_f_def}\n[?def g scope=public pure (\$x::int) [* \$x 2]]')
	assert second.exit_code == 0, second.output
	assert !second.output.contains("refused f/1: kept (the cache's mark)"), 'f: a mark of the call_d reason refused f after g changed: ${second.output}'
	assert second.output.contains('unit f ops'), 'f: the second run did not generate f: ${second.output}'
	assert nrm_answer(second.output) == nrm_answer(first.output)
}

// g — a refusal on a callee's answer keeps no mark: f matches on g's answer
// (an element, opaque to the native subset: 'match_ on o'). That answer's
// kind is g's and the shape this process noted of it, not f's own tree or
// its signature, so a later process may generate f (connector 75's c--attr
// and c--same-origin: refused in a first process on an answer not noted yet,
// generated or host-bound in the next ones; box-p s5d RANLIST 12,000)
const nrm_g_lib = "[?def f scope=public pure (\$x::int) [?match [\$g \$x] [case [ref] 1] [case _ 2]]]
[?def g scope=public pure (\$x::int) [?if [= [% \$x 2] 0] [then [ref url='a']] [else [call url='b']]]]"

fn test_g_a_refusal_on_a_callee_answer_keeps_no_mark() {
	env := nrm_env('g') or { return }
	first := nrm_run_g(env, nrm_g_lib)
	assert first.exit_code == 0, first.output
	assert first.output.contains(') at match_ on '), 'g: the first run did not refuse f at its match on g\'s answer: ${first.output}'
	second := nrm_run_g(env, nrm_g_lib)
	assert second.exit_code == 0, second.output
	assert !second.output.contains("refused f/1: kept (the cache's mark)"), 'g: f\'s refusal on its callee\'s answer was kept: ${second.output}'
	assert nrm_answer(second.output) == nrm_answer(first.output)
}

// h — a nameless body (a [?fn] literal; a nested call's unit is nameless as
// well) has no text hash: its mark is keyed by its own place and compiled
// tree (native_hb_ident, cx-core-code#472), never by its signature alone
// (design-core473b 15:37 ET 12-17: every unnamed unit of one signature
// shared ONE key, so one refused (i) body refused every other (i) body in
// any program on that cache)
//   h1  one program's [?fn ($i)] refused at its match_, then another
//       program's [?fn ($i)] that generates on a clean cache: it still
//       generates and names no kept refusal
//   h2  the first program again: its own [?fn ($i)] reads its mark and is
//       not generated again (red before: a nameless body kept no mark)
const nrm_h_timed = "[?def timed (\$n \$f) [?reduce [\$range 1 \$n] [using [?fn (\$prev \$i) [\$f \$i]]] [init null]]]"

const nrm_h_refused = "${nrm_h_timed}
[\$timed 300 [?fn (\$i) [?match [?if [= [% \$i 2] 0] [then [ref url='a']] [else [call url='b']]] [case [ref] \"ref\"] [case [call] \"call\"] [case _ \"other\"]]]]"

const nrm_h_native = "${nrm_h_timed}
[?let [= \$m 64] [\$timed 300 [?fn (\$i) [\$sum [?for [in \$j [\$range 0 [- \$m 1]]] [yield [* \$i \$j]]]]]]]"

fn nrm_run_src(env string, src string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nrm_h_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'main.cx')
	os.write_file(path, src) or { panic(err) }
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

fn test_h_a_nameless_body_keys_its_mark_by_its_place_and_tree() {
	env := nrm_env('h') or { return }
	alone := nrm_run_src(nrm_env('h0') or { return }, nrm_h_native)
	assert alone.exit_code == 0, alone.output
	assert alone.output.contains('cx-native: unit  ops'), 'h: on a clean cache the second program\'s [?fn (\$i)] made no native unit (the test\'s premise): ${alone.output}'
	first := nrm_run_src(env, nrm_h_refused)
	assert first.exit_code == 0, first.output
	assert first.output.contains('refused (i) at match_ on o'), 'h: the first program\'s [?fn (\$i)] was not refused at its match_ (the test\'s premise): ${first.output}'
	second := nrm_run_src(env, nrm_h_native)
	assert second.exit_code == 0, second.output
	assert !second.output.contains("refused /1: kept (the cache's mark)"), 'h1: another program\'s refused [?fn (\$i)] stopped this one: ${second.output}'
	assert second.output.contains('cx-native: unit  ops'), 'h1: the [?fn (\$i)] that generates on a clean cache made no unit after the other program ran: ${second.output}'
	assert nrm_answer(second.output) == nrm_answer(alone.output)
	again := nrm_run_src(env, nrm_h_refused)
	assert again.exit_code == 0, again.output
	assert !again.output.contains('refused (i) at match_ on o'), 'h2: the refused [?fn (\$i)] was generated again: ${again.output}'
	assert again.output.contains("refused /1: kept (the cache's mark)"), 'h2: the refused [?fn (\$i)] names no kept refusal: ${again.output}'
	assert nrm_answer(again.output) == nrm_answer(first.output)
}
