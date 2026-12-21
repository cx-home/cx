module main

import os
import testenv

// native_effects_par_test.v — family C of native effects (cx-private#2046, the
// native effects design §2): a [par] map above the bound whose body calls an
// effectful def runs as a native parallel loop, each worker with a host ctx of
// its own (a cloned env, its own NIn, par_worker_begin/end), and a future
// ([?async] / [?await]) runs in native code. Built with
// `cx build --native --native-only`, the executable answers as the walker does
// (the written lines compared as a multiset: order across workers is the
// walker's nondeterminism) and the strict check passes: no def ran outside
// native code.

const nep_par_program = "[?lib 'cx-stdlib/env' as=env]
[?def note impure (\$i) [\$env:write-line [\$string \$i]]]
[?def sq impure (\$n) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [?let [= \$_ [\$note \$i]] [* \$i \$i]]]] [par]]]]
[\$sum [\$sq 300]]
"

fn nep_build(name string, src string) (os.Result, string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nep-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	return r, out, dir
}

fn nep_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn nep_walker(src string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
}

fn nep_sorted(s string) []string {
	mut ls := s.trim_space().split_into_lines()
	ls.sort()
	return ls
}

fn test_a_par_map_whose_body_writes_runs_native_and_answers_the_walkers() {
	if !nep_kit() {
		return
	}
	walker := nep_walker(nep_par_program)
	assert walker.exit_code == 0, walker.output
	r, out, dir := nep_build('parw', nep_par_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_STRICT=1 CX_NATIVE_TRACE=1 ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'strict run: ${run.output}'
	got := run.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
	assert nep_sorted(got) == nep_sorted(walker.output), 'lines (as a multiset) and answer: ${got} vs ${walker.output}'
	assert run.output.contains('cx-native: native [par] loop, '), 'the map did not run as a native loop: ${run.output}'
}


// C1: a [par] map above the bound whose share makes a host call (a pure one:
// [$string] of a float, the evaluator's own builtin through ctx->hcall) runs as
// the native parallel loop, each worker with a host ctx of its own (a cloned env,
// its own NIn, par_worker_begin/end) — the worker was refused at any host site
// and the map left for the evaluator's par_map
const nep_host_program = "[?def f (\$n) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [\$sum [?for [in \$j [\$range 1 3]] [yield [?if [= [\$string [* 0.5e0 [+ \$i \$j]]] '6.0e0'] [then \$i] [else 1]]]]]]] [par]]]]
[\$sum [\$f 300]]
"

fn test_a_par_map_whose_share_makes_a_host_call_runs_native_on_worker_host_ctxs() {
	if !nep_kit() {
		return
	}
	walker := nep_walker(nep_host_program)
	assert walker.exit_code == 0, walker.output
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nep-host-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'host.cx')
	out := os.join_path(dir, 'host')
	os.write_file(prog, nep_host_program) or { panic(err) }
	env := 'env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${env} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, 'build: ${b.output}'
	for _ in 0 .. 3 {
		run := os.execute("perl -e 'alarm 120; exec @ARGV' ${env} CX_NATIVE_TRACE=1 ${os.quoted_path(out)}")
		assert run.exit_code == 0, run.output
		got := run.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
		assert got == walker.output.trim_space(), '${got} vs ${walker.output}'
		assert run.output.contains('host site(s) per worker'), 'the share\'s host call kept the map off the native loop: ${run.output}'
		assert !run.output.contains('did not answer'), run.output
	}
}

// C-CAP: a command's [effects] narrowing holds on its [par] workers in native
// code as on the walker (code.md §12.2.7, conformance code.cxd cmd-002): a def
// declaring [effects [read]] whose [par] map's share makes an effect call it
// does not declare ($uuid:v4, random, through an impure def) answers CXER0271
// under a read+random grant, never a sum. Red at dfdca224 on box-1's seam
// f141e346 (the native workers adopt the caller thread's capabilities, which
// the command's native run never narrowed): each worker drew a uuid. Built
// --native-only: on box-1's seam 09a6b35c the training run narrows the command
// (cmd-002 fixed) and answers CXER0271, which a plain --native build refuses;
// --native-only accepts it and grades OUT's error against the walker's
const nep_cap_program = "[?lib 'cx-stdlib/uuid' as=uuid]
[?def draw impure (\$i) [\$uuid:v4]]
[?def run impure [effects [read]] (\$n) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [?let [= \$u [\$draw \$i]] [* \$i \$i]]]] [par]]]]
[\$sum [\$run 300]]
"

fn test_a_commands_par_workers_keep_its_effects_narrowing_natively() {
	if !nep_kit() {
		return
	}
	cx := testenv.cx_bin()
	grant := '--allow-read --allow-random'
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${grant} -e ${os.quoted_path(nep_cap_program)}')
	assert walker.output.contains('CXER0271'), 'the walker refuses the undeclared effect: ${walker.output}'
	dir := os.join_path(os.temp_dir(), 'cx-nep-cap-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'cap.cx')
	out := os.join_path(dir, 'cap')
	os.write_file(prog, nep_cap_program) or { panic(err) }
	env := 'env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${env} ${os.quoted_path(cx)} build --native --native-only ${grant} ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, 'build: ${b.output}'
	for _ in 0 .. 3 {
		run := os.execute("perl -e 'alarm 120; exec @ARGV' ${env} CX_NATIVE_TRACE=1 ${os.quoted_path(out)}")
		got := run.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
		assert got.contains('CXER0271'), 'a [par] worker of the command drew past its [effects [read]]: ${got}'
		assert run.exit_code != 0, run.output
		assert run.output.contains('cx-native: native [par] loop, '), 'the map did not run as a native loop: ${run.output}'
	}
}

// C3: a [par] map above the bound whose items answer a collection (a row of floats
// per item, as mandelbrot's rows and fannkuch's tuples are) runs as the native
// parallel loop, each answer copied out of its worker's arena into the caller's —
// the native loop took scalar answers only and the map left for the par_map
const nep_rows_program = "[?def rows (\$n) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [?for-array [in \$j [\$range 1 3]] [yield [* 1.5e0 [+ \$i \$j]]]]]] [par]]]]
[?def total (\$n) [\$sum [?for [in \$r [\$rows \$n]] [yield [\$sum [?for [in \$x \$r] [yield \$x]]]]]]]
[\$total 300]
"

fn test_a_par_map_whose_items_answer_rows_runs_native() {
	if !nep_kit() {
		return
	}
	walker := nep_walker(nep_rows_program)
	assert walker.exit_code == 0, walker.output
	r, out, dir := nep_build('rows', nep_rows_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_STRICT=1 CX_NATIVE_TRACE=1 ${os.quoted_path(out)}")
	assert run.exit_code == 0, 'strict run: ${run.output}'
	got := run.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
	assert got == walker.output.trim_space(), '${got} vs ${walker.output}'
	assert run.output.contains('cx-native: native [par] loop, '), 'the row map did not run as a native loop: ${run.output}'
}
