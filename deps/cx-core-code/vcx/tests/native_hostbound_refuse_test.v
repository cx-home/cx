module main

import os
import testenv

// native_hostbound_refuse_test.v — https://github.com/cx-home/cx-core-code/issues/371:
// native on (the default) ran the cx-platform/connector http walk slower than
// CX_NATIVE=0. After cuts 1 and 2 the rest was units that mostly call back
// into the host: c--digits-from is one $str-slice and one $str-contains a step
// (two host call sites) around one compare and one add, and each step paid the
// native call's marshalling and then the same builtin search the compiled form
// makes (CX_NATIVE_TRACE: ~19,500 of ~21,000 native events of a 500-page walk
// were host calls from such units). A def whose body has at least as many host
// call sites as native operations is now refused at generation ("host-bound",
// named in CX_NATIVE_TRACE) and runs as the compiled form; CX_NATIVE_HOSTBOUND=0
// is the off arm.
//   a — a def shaped like c--digits-from makes no native unit: no native call,
//       the refusal named host-bound, and it answers as the walker
//   b — a def that sums an 8,000-int sequence still runs natively, and answers
//       as the walker
//   c — the refusal is kept in the native cache: a second process on the same
//       cache generates nothing for the host-bound def (each generation cost
//       ~1.4 ms; the connector walk regenerated ~100 refused units a run)
//   d — a kind dispatcher (c--confine's shape: [= $k "mock"] ... tests around
//       one host call that does the work) makes no native unit: a string
//       literal test is not counted as a native operation (the connector's
//       three dispatchers cost 0.60 G of a 500-page walk native)

// nhb_lib — the defs, in a library by path (a library def's native calls are
// named in the [ncall-prof …] lines; a program's own defs are not)
const nhb_lib = "[?def digits-from scope=public pure [returns bool] (\$s::string \$i::int \$n::int)
  [?if [> \$i \$n] [then true]
    [else [?if [\$str-contains \"0123456789\" [\$str-slice \$s \$i \$i]]
            [then [\$digits-from \$s [+ \$i 1] \$n]]
            [else false]]]]]
[?def tally scope=public (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]
[?def kind-key scope=public pure (\$k::string) [?if [= \$k \"a\"] [then \"x\"] [else \$k]]]
[?def same scope=public pure (\$r \$c) [?if [= [\$string \$r@url] [\$string \$c@url]] [then \$c] [else \$r]]]
[?def confine scope=public pure (\$kind::string \$r \$c)
  [?let [= \$k [\$kind-key \$kind]]
    [?if [= \$k \"mock\"] [then \$r]
      [else [?if [= \$k \"db\"] [then \$c]
        [else [?if [or [= \$k \"ftp\"] [= \$k \"sftp\"]] [then \$r] [else [\$same \$r \$c]]]]]]]]]"

const nhb_digits = "[?lib './nhb_lib.cx' as=hb]
[?to-sequence [?for [in \$k [\$range 1 600]]
  [yield [\$hb:digits-from [?if [= [% \$k 7] 0] [then \"12a45\"] [else \"1234567890\"]] 1 [?if [= [% \$k 7] 0] [then 5] [else 10]]]]]]"

const nhb_disp = "[?lib './nhb_lib.cx' as=hb]
[?let [= \$r [ref url='http://a/x']] [= \$c [call url='http://a/y' method='GET']]
  [?to-sequence [?for [in \$k [\$range 1 600]] [yield [\$string [\$hb:confine [?if [= [% \$k 5] 0] [then \"db\"] [else \"http\"]] \$r \$c]@url]]]]]"

const nhb_sum = "[?lib './nhb_lib.cx' as=hb]
[?let [= \$big [?to-sequence [\$range 1 8000]]] ([\$hb:tally \$big], [\$hb:tally \$big], [\$hb:tally \$big], [\$hb:tally \$big])]"

fn nhb_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nhb_${os.getpid()}_${program.len}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'main.cx')
	os.write_file(os.join_path(dir, 'nhb_lib.cx'), nhb_lib) or { panic(err) }
	os.write_file(path, program) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

// nhb_calls — the native calls of DEF summed over the run's [ncall-prof …]
// lines (CX_NATIVE_CALL_PROF=1), and the output without the prof and trace lines
fn nhb_calls(out string, def string) (u64, string) {
	mut calls := u64(0)
	mut rest := out
	for {
		i := rest.index('[ncall-prof ') or { break }
		j := rest.index_after(']', i) or { break }
		line := rest[i..j + 1]
		fs := line.trim('[]').split(' ')
		if fs.len > 1 && fs[1] == def {
			for f in fs {
				if f.starts_with('calls=') {
					calls += f.all_after('=').u64()
				}
			}
		}
		rest = rest[..i] + rest[j + 1..]
	}
	return calls, rest.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn nhb_native_env(tag string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nhb_home_${os.getpid()}_${tag}')
	os.mkdir_all(dir) or { panic(err) }
	return 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} CX_NATIVE=sync CX_NATIVE_CALL_PROF=1 CX_NATIVE_TRACE=1 CX_NATIVE_HOSTBOUND=1'
}

fn test_a_a_host_bound_def_makes_no_native_unit() {
	walker := nhb_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_digits)
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('a') or { return }
	nat := nhb_run(env, nhb_digits)
	assert nat.exit_code == 0, nat.output
	calls, out := nhb_calls(nat.output, 'digits-from')
	println('nhb a: digits-from ran ${calls} native calls')
	assert calls == 0, 'a: the host-bound def ran ${calls} native calls (a unit made): ${nat.output}'
	assert nat.output.contains('host-bound'), 'a: the refusal is not named host-bound in CX_NATIVE_TRACE: ${nat.output}'
	assert out == walker.output.trim_space(), 'a: native ${out} vs walker ${walker.output}'
}

fn test_b_a_pure_compute_def_still_runs_natively() {
	walker := nhb_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_sum)
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('b') or { return }
	nat := nhb_run(env, nhb_sum)
	assert nat.exit_code == 0, nat.output
	calls, out := nhb_calls(nat.output, 'tally')
	assert calls >= 1, 'b: the summing def ran no native call: ${nat.output}'
	assert out == walker.output.trim_space(), 'b: native ${out} vs walker ${walker.output}'
}

fn test_c_a_second_process_does_not_generate_the_host_bound_def_again() {
	env := nhb_native_env('c') or { return }
	first := nhb_run(env, nhb_digits)
	assert first.exit_code == 0, first.output
	assert first.output.contains('unit digits-from ops'), 'c: the first run did not generate digits-from: ${first.output}'
	second := nhb_run(env, nhb_digits)
	assert second.exit_code == 0, second.output
	calls, out := nhb_calls(second.output, 'digits-from')
	assert calls == 0, 'c: the second run ran ${calls} native calls of digits-from'
	assert !second.output.contains('unit digits-from ops'), 'c: the second run generated digits-from again: ${second.output}'
	assert second.output.contains("refused digits-from/3: host-bound (the cache's mark)"), 'c: the second run does not name the kept refusal: ${second.output}'
	_, out1 := nhb_calls(first.output, 'digits-from')
	assert out == out1, 'c: second ${out} vs first ${out1}'
}

fn test_d_a_kind_dispatcher_makes_no_native_unit() {
	walker := nhb_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_disp)
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('d') or { return }
	nat := nhb_run(env, nhb_disp)
	assert nat.exit_code == 0, nat.output
	calls, out := nhb_calls(nat.output, 'confine')
	println('nhb d: confine ran ${calls} native calls')
	assert calls == 0, 'd: the dispatcher ran ${calls} native calls (a unit made): ${nat.output}'
	assert nat.output.contains('host-bound'), 'd: the refusal is not named host-bound: ${nat.output}'
	assert out == walker.output.trim_space(), 'd: native ${out} vs walker ${walker.output}'
}

// https://github.com/cx-home/cx-core-code/issues/425: the cache's mark is read
// before EVERY generation of a def, the held attempt's too. A def's first call
// whose answer the caller holds (a [?let] binding, a call's argument) tries its
// unit at once (native_gen_at's held shapes, change 16); that attempt read no
// mark and wrote none, so a host-bound def was generated again in every
// process and only then refused (flow saga 300: 14 of 47 units a warm
// process, generated and refused in the same process, peak RSS +3.3 MB).
//   e — a host-bound def whose first call is held: the first process
//       generates it (on the held attempt) and keeps the refusal; a second
//       process on the same cache generates nothing for it on any attempt,
//       and answers as the first; CX_NATIVE_HOSTBOUND=0 still generates it
const nhb_held = "[?lib './nhb_lib.cx' as=hb]
[?def keep (\$b) [?if \$b [then 1] [else 0]]]
[?def first (\$n) [?let [= \$b [\$hb:digits-from \"1234567890\" 1 \$n]] [?if \$b [then 1] [else 0]]]]
([\$first 10], [\$keep [\$hb:digits-from \"12a45\" 1 5]])
[?to-sequence [?for [in \$k [\$range 1 600]]
  [yield [\$hb:digits-from [?if [= [% \$k 7] 0] [then \"12a45\"] [else \"1234567890\"]] 1 [?if [= [% \$k 7] 0] [then 5] [else 10]]]]]]"

fn test_e_a_held_first_call_reads_the_kept_refusal_before_generating() {
	env := nhb_native_env('e') or { return }
	first := nhb_run(env, nhb_held)
	assert first.exit_code == 0, first.output
	assert first.output.contains('unit digits-from ops'), 'e: the first run did not generate digits-from: ${first.output}'
	second := nhb_run(env, nhb_held)
	assert second.exit_code == 0, second.output
	assert !second.output.contains('unit digits-from ops'), 'e: the second run generated digits-from again (the held attempt read no mark): ${second.output}'
	assert second.output.contains("refused digits-from/3: host-bound (the cache's mark)"), 'e: the second run does not name the kept refusal: ${second.output}'
	_, out1 := nhb_calls(first.output, 'digits-from')
	_, out2 := nhb_calls(second.output, 'digits-from')
	assert out2 == out1, 'e: second ${out2} vs first ${out1}'
	// the held attempt is the one this row reads: the first run's generation
	// of digits-from is named held on its trace line
	assert first.output.contains('unit digits-from ops') && first.output.split_into_lines().any(it.contains('unit digits-from ops') && it.contains(' held true')), 'e: no held generation of digits-from in the first run (the row reads nothing): ${first.output}'
	off := nhb_run(env.replace('CX_NATIVE_HOSTBOUND=1', 'CX_NATIVE_HOSTBOUND=0'), nhb_held)
	assert off.exit_code == 0, off.output
	assert off.output.contains('unit digits-from ops'), 'e: CX_NATIVE_HOSTBOUND=0 did not generate digits-from: ${off.output}'
}

// https://github.com/cx-home/cx-core-code/issues/425 (design-core422b 12:48):
// the mark is keyed by the KIND of attempt. A held attempt generates on guessed
// answer shapes (native_gen_at: rhint nil, tree, ...), a plain one on the
// answer the def's own runs noted, so the host-bound count can differ between
// them: a held refusal must not set a later process's plain attempt to state 3
// for good, nor a plain refusal stop a held attempt.
//   f — a process whose only call of digits-from is held writes the held
//       mark alone: the next process's plain calls still generate it (and
//       then keep their own refusal); a process whose calls are all plain
//       writes the plain mark alone: the next process's held call still
//       generates it
const nhb_held_only = "[?lib './nhb_lib.cx' as=hb]
[?def first (\$n) [?let [= \$b [\$hb:digits-from \"1234567890\" 1 \$n]] [?if \$b [then 1] [else 0]]]]
[\$first 10]"

fn test_f_the_held_and_the_plain_attempt_keep_marks_of_their_own() {
	env := nhb_native_env('f1') or { return }
	held := nhb_run(env, nhb_held_only)
	assert held.exit_code == 0, held.output
	assert held.output.split_into_lines().any(it.contains('unit digits-from ops') && it.contains(' held true')), 'f: the held-only run made no held generation of digits-from: ${held.output}'
	plain := nhb_run(env, nhb_digits)
	assert plain.exit_code == 0, plain.output
	assert plain.output.contains('unit digits-from ops'), 'f: the held attempt\'s mark stopped the next process\'s plain attempt (no generation): ${plain.output}'
	env2 := nhb_native_env('f2') or { return }
	plain2 := nhb_run(env2, nhb_digits)
	assert plain2.exit_code == 0, plain2.output
	assert plain2.output.contains('unit digits-from ops'), 'f: the plain run did not generate digits-from: ${plain2.output}'
	held2 := nhb_run(env2, nhb_held_only)
	assert held2.exit_code == 0, held2.output
	assert held2.output.split_into_lines().any(it.contains('unit digits-from ops') && it.contains(' held true')), 'f: the plain attempt\'s mark stopped the next process\'s held attempt (no held generation): ${held2.output}'
	held3 := nhb_run(env2, nhb_held_only)
	assert held3.exit_code == 0, held3.output
	assert !held3.output.contains('unit digits-from ops'), 'f: the held attempt did not keep its own refusal: ${held3.output}'
	assert held3.output.contains("refused digits-from/3: host-bound (the cache's mark) held"), 'f: the held run does not name its kept refusal: ${held3.output}'
}

// https://github.com/cx-home/cx-core-code/issues/472: a nameless body (a [?fn]
// literal, a program's top-level form) has no text hash, so its mark's key was
// its parameter shapes and the build's salt alone: one host-bound nameless
// body marked EVERY nameless body with the same parameter shapes in every
// later process (the benchmark's json-codec `[?fn () [$json:parse $text]]`
// stopped par-map's body: 17 % more instructions until the cache was cleared).
// The mark names such a body by its own place and form (native_hb_ident).
//   g1  the host-bound [?fn ()] of one program, then another program's
//       [?fn ()] that generates on a clean cache: it still generates and
//       names no kept refusal (red before: `refused /0: host-bound (the
//       cache's mark)`, no unit)
//   g2  the first program again, twice: its own host-bound [?fn ()] and
//       json's parse are refused by their marks and generated no more, so
//       #371's saving stays for a body with no text hash (parse is signed
//       anew by its second process and keeps its mark from there on, as
//       before this change — the third run is the settled one)
const nhb_fn_host = "[?lib 'cx-stdlib/json' as=json]
[?def timed (\$n \$f) [?reduce [\$range 1 \$n] [using [?fn (\$prev \$i) [\$f]]] [init null]]]
[?let [= \$text \"{\\\"a\\\": 1}\"] [\$timed 300 [?fn () [\$json:parse \$text]]]]"

const nhb_fn_native = "[?def timed (\$n \$f) [?reduce [\$range 1 \$n] [using [?fn (\$prev \$i) [\$f]]] [init null]]]
[?let [= \$m 64] [\$timed 300 [?fn () [\$sum [?for [in \$j [\$range 0 [- \$m 1]]] [yield [* \$m \$j]]]]]]]"

fn test_g_a_host_bound_nameless_body_marks_no_other_nameless_body() {
	env := nhb_native_env('g') or { return }
	alone := nhb_run(nhb_native_env('g0') or { return }, nhb_fn_native)
	assert alone.exit_code == 0, alone.output
	assert alone.output.contains('cx-native: unit  ops 4 hosts 0'), 'g: on a clean cache the second program\'s [?fn ()] made no native unit (the test\'s premise): ${alone.output}'
	first := nhb_run(env, nhb_fn_host)
	assert first.exit_code == 0, first.output
	assert first.output.contains('refused () at host-bound'), 'g: the first program\'s [?fn ()] was not refused host-bound (the test\'s premise): ${first.output}'
	second := nhb_run(env, nhb_fn_native)
	assert second.exit_code == 0, second.output
	assert !second.output.contains("refused /0: host-bound (the cache's mark)"), 'g1: another program\'s host-bound [?fn ()] stopped this one: ${second.output}'
	assert second.output.contains('cx-native: unit  ops 4 hosts 0'), 'g1: the [?fn ()] that generates on a clean cache made no unit after the other program ran: ${second.output}'
	_, out := nhb_calls(second.output, 'timed')
	_, out0 := nhb_calls(alone.output, 'timed')
	assert out == out0, 'g1: answer ${out} vs the clean cache\'s ${out0}'
	mid := nhb_run(env, nhb_fn_host)
	assert mid.exit_code == 0, mid.output
	again := nhb_run(env, nhb_fn_host)
	assert again.exit_code == 0, again.output
	assert again.output.contains("refused parse/1: host-bound (the cache's mark)"), 'g2: the named host-bound def lost its kept refusal: ${again.output}'
	assert again.output.contains("refused /0: host-bound (the cache's mark)"), 'g2: the host-bound [?fn ()] lost its kept refusal: ${again.output}'
	assert !again.output.contains('cx-native: unit  ops 0 hosts 1'), 'g2: the host-bound [?fn ()] was generated again: ${again.output}'
}

// nhb_fn_even — https://github.com/cx-home/cx-core-code/issues/472: the body
// [$json:emit $p.last] is one host call site around one native operation (the
// field read). As a native unit every call pays the marshalling and then makes
// the same host call the compiled form makes: json-codec's emit row read 6 to
// 8 % more instructions with the unit than without it.
const nhb_fn_even = "[?lib 'cx-stdlib/json' as=json]
[?def timed (\$n \$f) [?reduce [\$range 1 \$n] [using [?fn (\$prev \$i) [\$f]]] [init null]]]
[?let [= \$p {last: [\$json:parse \"{\\\"a\\\": 1}\"]}] [\$timed 300 [?fn () [\$json:emit \$p.last]]]]"

fn test_h_a_body_of_as_many_host_calls_as_native_operations_makes_no_native_unit() {
	walker := nhb_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_fn_even)
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('h') or { return }
	nat := nhb_run(env, nhb_fn_even)
	assert nat.exit_code == 0, nat.output
	assert nat.output.contains('cx-native: unit  ops 1 hosts 1'), 'h: the [?fn ()] is not one host call site and one native operation (the test\'s premise): ${nat.output}'
	calls, out := nhb_calls(nat.output, '')
	println('nhb h: the one-host one-operation [?fn ()] ran ${calls} native calls')
	assert nat.output.contains('refused () at host-bound (by design, cx-core-code#371): 1 host call sites, 1 native operations'), 'h: the body was not refused host-bound: ${nat.output}'
	assert calls == 0, 'h: the body ran ${calls} native calls (a unit made): ${nat.output}'
	assert out == walker.output.trim_space(), 'h: native ${out} vs walker ${walker.output}'
	// h2: the refusal is kept, a second process reads the cache's mark
	again := nhb_run(env, nhb_fn_even)
	assert again.exit_code == 0, again.output
	assert again.output.contains("refused /0: host-bound (the cache's mark)"), 'h2: the even body\'s refusal kept no mark: ${again.output}'
	// h3: a build's training run (CX_NATIVE_EMIT) keeps the first threshold and
	// does not read that mark, on the cache the running program marked: the
	// guide's forms-data-orders example linked no native function otherwise
	emit := os.join_path(os.temp_dir(), 'cx_nhb_emit_${os.getpid()}')
	os.mkdir_all(emit) or { panic(err) }
	defer {
		os.rmdir_all(emit) or {}
	}
	train := nhb_run('${env} CX_NATIVE_EMIT=${os.quoted_path(emit)}', nhb_fn_even)
	assert train.exit_code == 0, train.output
	assert train.output.contains('cx-native: unit  ops 1 hosts 1'), 'h3: the training run did not try the even body (the test\'s premise): ${train.output}'
	assert !train.output.contains('1 host call sites, 1 native operations'), 'h3: the training run refused the even body host-bound: ${train.output}'
	assert !train.output.contains("refused /0: host-bound (the cache's mark)"), 'h3: the training run read the running program\'s mark: ${train.output}'
	_, tout := nhb_calls(train.output, '')
	assert tout == walker.output.trim_space(), 'h3: training ${tout} vs walker ${walker.output}'
}

// https://github.com/cx-home/cx-core-code/issues/473 (S2, DESIGN-473 C1): the
// whole-def count passes a def whose loop is calls to refused defs — the
// connector's s--page-idvs (`ops 19 hosts 3`), whose [?to-sequence [?for …]]
// the compiled tree runs whole at one 'cn' site: the unit converts the page's
// records and items for it on every call and gains nothing (row 75: 59,577
// values converted by s--page-idvs and s--page-vstates). A loop whose body
// holds at least as many calls to refused defs as native operations (a loop
// run at a 'cn' site holds none) makes the unit host-bound now, named by
// design on the trace line, with the cache's mark; CX_NATIVE_LOOP_HOSTBOUND=0
// is the off arm.
//   i — a [?for] over a range whose body calls two host-bound defs and one
//       [$nth] makes no native unit (on abd43766c: unit idvs, 401 values
//       converted a call), names the loop, and answers as the walker; a
//       second process reads the kept refusal and generates nothing for it
//   j — a loop of arithmetic with one call of a refused def a turn still
//       runs natively, and answers as the walker
const nhb_loop_lib = '[?def hb-get scope=public pure [returns any] (\$m \$k::string) [\$map-get \$m \$k]]
[?def hb-id scope=public pure [returns any] (\$v) [\$str-to-int [\$str-trim [\$string \$v]]]]
[?def hb-num scope=public pure [returns int] (\$m) [\$str-to-int [\$str-trim [\$string [\$map-get \$m "id"]]]]]
[?def idvs scope=public pure [returns any] (\$items \$n::int)
  [?if [= [\$count \$items] 0] [then ()]
    [else [?let [= \$f [and [> [\$count \$items] 0] [= [\$count \$items] [* \$n 1]]]]
      [?to-sequence [?for [in \$i [\$range 1 [\$count \$items]]]
        [= \$id [\$hb-id [\$hb-get [\$nth \$items \$i] "id"]]]
        [yield [?match \$id [case [err] 0] [else \$id]]]]]]]]]
[?def tot scope=public pure [returns any] (\$items \$n::int)
  [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [+ [* \$i 3] [- [* \$i \$i] [\$hb-num [\$nth \$items \$i]]]]]]]]'

const nhb_loop_idvs = "[?lib './nhb_lib.cx' as=hb]
[?let [= \$items [?to-array [?for [in \$k [\$range 1 200]] [yield {id: [\$string \$k]}]]]]
  [\$sum [?for [in \$j [\$range 1 100]] [yield [\$sum [\$hb:idvs \$items 200]]]]]]"

const nhb_loop_tot = "[?lib './nhb_lib.cx' as=hb]
[?let [= \$items [?to-array [?for [in \$k [\$range 1 200]] [yield {id: [\$string \$k]}]]]]
  [\$sum [?for [in \$j [\$range 1 100]] [yield [\$sum [\$hb:tot \$items 200]]]]]]"

// nhb_run_lib: nhb_run with LIB as the program's ./nhb_lib.cx, in a directory of TAG's
fn nhb_run_lib(env string, lib string, program string, tag string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nhb_${os.getpid()}_${tag}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'main.cx')
	os.write_file(os.join_path(dir, 'nhb_lib.cx'), lib) or { panic(err) }
	os.write_file(path, program) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

fn test_i_a_loop_of_calls_to_refused_defs_makes_no_native_unit() {
	walker := nhb_run_lib('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_loop_lib, nhb_loop_idvs, 'gw')
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('g') or { return }
	nat := nhb_run_lib(env, nhb_loop_lib, nhb_loop_idvs, 'g1')
	assert nat.exit_code == 0, nat.output
	assert nat.output.contains("refused (A[r{2:id=s;}], i) at host-bound (by design, cx-core-code#371): a loop"), 'i: idvs was not refused host-bound for its loop: ${nat.output}'
	calls, out := nhb_calls(nat.output, 'idvs')
	println('nhb g: idvs ran ${calls} native calls')
	assert calls == 0, 'i: the loop of refused calls ran ${calls} native calls (a unit made): ${nat.output}'
	assert out == walker.output.trim_space(), 'i: native ${out} vs walker ${walker.output}'
	second := nhb_run_lib(env, nhb_loop_lib, nhb_loop_idvs, 'g2')
	assert second.exit_code == 0, second.output
	assert !second.output.contains('unit idvs ops'), 'i: the second run generated idvs again: ${second.output}'
	assert second.output.contains("refused idvs/2: host-bound (the cache's mark)"), 'i: the second run does not name the kept refusal: ${second.output}'
	calls2, out2 := nhb_calls(second.output, 'idvs')
	assert calls2 == 0 && out2 == out, 'i: second run ${calls2} calls, ${out2} vs ${out}'
	envoff := nhb_native_env('goff') or { return }
	off := nhb_run_lib(envoff + ' CX_NATIVE_LOOP_HOSTBOUND=0', nhb_loop_lib, nhb_loop_idvs, 'g3')
	assert off.exit_code == 0, off.output
	offc, offo := nhb_calls(off.output, 'idvs')
	assert offc >= 1, 'i: CX_NATIVE_LOOP_HOSTBOUND=0 made no unit of idvs: ${off.output}'
	assert offo == out, 'i: off arm ${offo} vs ${out}'
}

fn test_j_a_loop_of_arithmetic_with_one_refused_call_a_turn_still_runs_natively() {
	walker := nhb_run_lib('CX_COMPILED_DEFS=0 CX_NATIVE=0', nhb_loop_lib, nhb_loop_tot, 'hw')
	assert walker.exit_code == 0, walker.output
	env := nhb_native_env('h') or { return }
	nat := nhb_run_lib(env, nhb_loop_lib, nhb_loop_tot, 'h1')
	assert nat.exit_code == 0, nat.output
	assert nat.output.contains('refused (r{2:id=s;}) at host-bound') || nat.output.contains('hb-num/1: host-bound'), 'j: hb-num, the call a turn, was not refused host-bound: ${nat.output}'
	calls, out := nhb_calls(nat.output, 'tot')
	println('nhb h: tot ran ${calls} native calls')
	assert calls >= 1, 'j: the arithmetic loop ran no native call: ${nat.output}'
	assert out == walker.output.trim_space(), 'j: native ${out} vs walker ${walker.output}'
}
