module main

import os
import testenv

// native_unboxed_numerics_test.v — cx-private#2051 (unboxed numerics in native
// code): n-body's arithmetic runs on unboxed doubles with no per-operation
// tag check, the program builds with `cx build --native --native-only` (no
// def runs outside native code), and the built executable answers the
// walker's bytes. The program is the Benchmarks Game port as the rows grade
// it (cx-examples a279459a, benchmarks/n-body), pinned under testdata.

const fixtures = os.join_path(@VMODROOT, 'tests', 'testdata', 'native_unboxed')

// nb_dir copies the pinned n-body program into a fresh directory (HOME for
// the run's native cache, the program beside its driver).
fn nb_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-unboxed-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	for f in ['n-body.cx', 'run.cx'] {
		os.cp(os.join_path(fixtures, f), os.join_path(dir, f)) or { panic(err) }
	}
	return dir
}

fn unboxed_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// unit_of answers the generated C of def NAME/ARITY from a CX_NATIVE_EMIT
// directory (units.txt: `key<TAB>name/arity` per unit the run generated).
fn unit_of(emit string, name string) string {
	units := os.read_file(os.join_path(emit, 'units.txt')) or {
		assert false, 'no units.txt in ${emit}: ${err}'
		return ''
	}
	for line in units.split_into_lines() {
		parts := line.split('\t')
		if parts.len == 2 && parts[1] == name {
			return os.read_file(os.join_path(emit, '${parts[0]}.c')) or {
				assert false, 'no ${parts[0]}.c for ${name}: ${err}'
				''
			}
		}
	}
	assert false, '${name} has no generated unit in ${emit}: ${units}'
	return ''
}

// unboxed_arith reads a unit's body: every value a C double, an int or a
// pointer to a record or an array — no opaque temporary (the shape of a
// value whose kind is read at run time), no evaluator call (the compiled
// tree's operator per operation), no kind switch; the arithmetic on
// temporaries of C's own operators.
fn unboxed_arith(c string, name string) {
	assert !c.contains('ctx->hcall'), '${name}: an evaluator call in the unit'
	assert !c.contains('switch ('), '${name}: a kind switch in the unit'
	mut opaque := 0
	mut doubles := 0
	mut ops := 0
	for line in c.split_into_lines() {
		if line.starts_with('  uint64_t t') && line.ends_with(' = 0;') {
			opaque++
		}
		if line.starts_with('  double t') && line.ends_with(' = 0;') {
			doubles++
		}
		if line.starts_with('  t') && line.contains(' = ')
			&& (line.contains(' + ') || line.contains(' - ') || line.contains(' * ')
			|| line.contains(' / ')) {
			ops++
		}
	}
	assert opaque == 0, '${name}: ${opaque} opaque temporaries (a tag read per use)'
	assert doubles > 0, '${name}: no double temporaries'
	assert ops >= 6, '${name}: ${ops} arithmetic statements on temporaries'
}

fn test_n_body_builds_native_only_with_no_fall_back() {
	if !unboxed_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := nb_dir('strict')
	defer {
		os.rmdir_all(dir) or {}
	}
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o n -- 1000')
	assert r.exit_code == 0, 'n-body builds --native-only: ${r.exit_code} ${r.output}'
	assert !r.output.contains('fell back'), 'no def fell back: ${r.output}'
	assert os.exists(os.join_path(dir, 'n')), 'the executable is written'
}

fn test_n_body_advance_and_pull_run_on_unboxed_doubles() {
	cx := testenv.cx_bin()
	dir := nb_dir('emit')
	defer {
		os.rmdir_all(dir) or {}
	}
	emit := os.join_path(dir, 'emit')
	// the training run of `cx build --native`: every def signed at its
	// first call, each generated source written to the emit directory
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert r.exit_code == 0, 'the training run: ${r.exit_code} ${r.output}'
	assert r.output.contains('-0.169075164'), 'the energy: ${r.output}'
	advance := unit_of(emit, 'advance/1')
	unboxed_arith(advance, 'advance')
	// pull inlined into advance's fold: the pair's distance through sqrt
	assert advance.contains('__builtin_sqrt'), 'advance: pull is inlined (its sqrt)'
	pull := unit_of(emit, 'pull/2')
	unboxed_arith(pull, 'pull')
	// offset (the sun's momentum: a [?let]-bound [?fn] called by key) runs
	// native too — no compiled-tree node in its unit
	offset := unit_of(emit, 'offset/1')
	assert !offset.contains('ctx->hcall'), 'offset: an evaluator call in the unit'
}

fn test_n_body_built_native_answers_the_walker_bytes() {
	if !unboxed_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := nb_dir('equal')
	defer {
		os.rmdir_all(dir) or {}
	}
	b := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all run.cx -o n -- 1000')
	assert b.exit_code == 0, 'n-body builds --native: ${b.output}'
	for n in ['1', '1000', '5000'] {
		w := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all run.cx ${n}')
		assert w.exit_code == 0, 'the walker at ${n}: ${w.output}'
		o := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=1 ./n ${n}')
		assert o.exit_code == 0, 'the executable at ${n} under the strict check: ${o.exit_code} ${o.output}'
		assert o.output == w.output, 'the executable answers the walker at ${n}: ${o.output} vs ${w.output}'
	}
}

// the shape by itself: a [?let]-bound [?fn] called with a literal key, its
// body a fold reading a record by that key, the answer an array of a record
// literal spliced with the tail of the input ([?drop 1 …])
const total_src = "[?lib 'cx-stdlib/map' as=map]
[?def total (\$rows)
  [?let [= \$sun [\$first \$rows]]
        [= \$p [?fn (\$k) [?reduce \$rows [using [?fn (\$s \$r) [+ \$s [* [\$map:get \$r \$k] \$r.w]]]] [init 0.0e0]]]]
    [?to-array ({a: [/ [\$p 'a'] \$sun.w], b: [/ [\$p 'b'] \$sun.w], w: \$sun.w}, [?splice [?drop 1 \$rows]])]]]
[\$total ({a: 1.5e0, b: 2.0e0, w: 2.0e0}, {a: 0.5e0, b: 1.0e0, w: 4.0e0}, {a: 3.0e0, b: 1.0e0, w: 1.0e0})]
"

fn test_a_let_bound_fn_called_by_literal_key_runs_native() {
	if !unboxed_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-unboxed-fnval-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'total.cx')
	os.write_file(prog, total_src) or { panic(err) }
	w := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert w.exit_code == 0, 'the walker: ${w.output}'
	assert w.output.contains('4.5') && w.output.contains('4'), 'the walker answers: ${w.output}'
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(cx)} build --native --native-only --allow-all total.cx -o total')
	assert r.exit_code == 0, 'a --native-only build of the let-bound [?fn] passes: ${r.exit_code} ${r.output}'
	assert !r.output.contains('fell back'), r.output
	o := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=1 ${os.quoted_path(os.join_path(dir, 'total'))}')
	assert o.exit_code == 0, 'the executable under the strict check: ${o.exit_code} ${o.output}'
	assert o.output == w.output, 'the executable answers the walker: ${o.output} vs ${w.output}'
}

// The loop's state is the loop's own (cx-private#2051, the loop arm). main's
// [?loop] hands $bodies to advance at every round, and advance's fold copies
// its init — the five bodies, a fresh array and five records — before its
// first step (reduce_fold's owned accumulator): 500,000 copies of the state
// over the run, ~11 ns a step on box-2, the whole of the loop's gap to Go's
// time (39.0 vs 33.4 ms at 500,000; the same C with the copy cut: 33.5).
// A loop name whose value every round is the round's own fresh value (the
// comprehension advance answers) and that the body reads once a round is
// the loop's own after its first round: a fold whose init it is copies it
// before the first round only (the flag `lo<k>_<i>` is 0 at the loop's
// entry and 1 after every [continue]); the first round still copies, so
// $start, read by [$energy $start] after the loop, is never written.
fn test_n_body_main_copies_its_loop_state_before_the_first_round_only() {
	cx := testenv.cx_bin()
	dir := nb_dir('loopown')
	defer {
		os.rmdir_all(dir) or {}
	}
	emit := os.join_path(dir, 'emit')
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert r.exit_code == 0, 'the training run: ${r.exit_code} ${r.output}'
	assert r.output.contains('-0.169075164'), 'the energy: ${r.output}'
	main_c := unit_of(emit, 'main/1')
	mut plain := 0
	mut guarded := 0
	mut turned := 0
	for line in main_c.split_into_lines() {
		if line.starts_with('  { cxa* ci_ = ') {
			plain++
		}
		if line.starts_with('  if (!lo') && line.contains(') { cxa* ci_ = ') {
			guarded++
		}
		if line.starts_with('  lo') && line.ends_with(' = 1;') {
			turned++
		}
	}
	assert plain == 0, 'main: ${plain} copies of a fold\'s init at every round of the step loop'
	assert guarded == 1, 'main: ${guarded} copies of the loop state guarded by its own flag (want 1: before the first round)'
	assert turned >= 1, 'main: the loop state\'s flag is never turned at a [continue]'
	// the advance unit on its own (a call from the evaluator): its init is
	// the caller's value, copied as before
	advance := unit_of(emit, 'advance/1')
	assert advance.contains('  { cxa* ci_ = '), 'advance alone: the fold still copies the caller\'s init'
}

// A loop over items polls the stop signal at every item (the bare poll),
// as before cx-private#2051's lever 2: the `(i & 63) == 0` stride made
// spectral-norm's inner A(i, j) * u[j] loop 6.4 % slower on box-2 (66 vs 62
// ms at n=1000, x3 interleaved; box-p +8.3 % at n=1000 and n=3000: the TRAIN
// 198 core pin's NATIVE-TIME BLOCK) — the same C loop with no poll at all is
// as slow, the bare poll's load and untaken branch are the fast form on arm64
// (a standalone C loop: bare 90.5 ms, stride 98.7, none 97.3, a down-counter
// 96.4, 64-item strips 97.4). The [?loop]'s head still polls once a round.
fn test_n_body_loops_poll_the_stop_signal_at_every_item() {
	cx := testenv.cx_bin()
	dir := nb_dir('sigpoll')
	defer {
		os.rmdir_all(dir) or {}
	}
	emit := os.join_path(dir, 'emit')
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert r.exit_code == 0, 'the training run: ${r.exit_code} ${r.output}'
	for name in ['advance/1', 'main/1'] {
		src := unit_of(emit, name)
		mut bare := 0
		mut strided := 0
		for line in src.split_into_lines() {
			if line == '  if (*ctx->sig) return 1;' {
				bare++
			}
			if line.contains('& 63) == 0 && *ctx->sig) return 1;') {
				strided++
			}
		}
		assert strided == 0, '${name}: ${strided} loops poll every 64th item (want every item)'
		assert bare >= 2, '${name}: ${bare} bare polls (want the fold and the comprehension at every item)'
	}
}

// loop_host_calls answers, per generated unit of a CX_NATIVE_EMIT directory,
// the evaluator calls written inside a [?loop]'s rounds (between its
// `L<k>_head` and `L<k>_end` labels).
fn loop_host_calls(emit string) []string {
	mut found := []string{}
	for f in os.ls(emit) or { [] } {
		if !f.ends_with('.c') {
			continue
		}
		c := os.read_file(os.join_path(emit, f)) or { continue }
		mut open := []string{}
		for line in c.split_into_lines() {
			l := line.trim_space()
			if l.starts_with('L') && l.ends_with('_head: ;') {
				open << l.all_before('_head')
			} else if l.starts_with('L') && l.ends_with('_end: ;') && open.len > 0
				&& open.last() == l.all_before('_end') {
				open.delete_last()
			} else if open.len > 0 && l.contains('ctx->hcall') {
				found << '${f} ${open.last()}: ${l}'
			}
		}
	}
	return found
}

// cx-private#2047 (TRAIN 208's n-body 40 -> 85 ms): run.cx's top-level form
// inlines main, whose [?loop]'s test [= $k $n] compares the int loop name
// with $n — [$str:to-int …]'s answer, an opaque value there. The test was the
// evaluator's '=' at a host site on every round (500,000 at n=500000); $n is
// read once in the int shape before the loop, and no unit makes an evaluator
// call inside a [?loop]'s rounds.
fn test_n_body_loop_test_over_an_opaque_int_makes_no_host_call() {
	cx := testenv.cx_bin()
	dir := nb_dir('hoist')
	defer {
		os.rmdir_all(dir) or {}
	}
	emit := os.join_path(dir, 'emit')
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert r.exit_code == 0, 'the training run: ${r.exit_code} ${r.output}'
	assert r.output.contains('-0.169075164'), 'the energy: ${r.output}'
	mut loops := 0
	for f in os.ls(emit) or { [] } {
		if f.ends_with('.c') {
			c := os.read_file(os.join_path(emit, f)) or { '' }
			loops += c.count('_head: ;')
		}
	}
	assert loops > 0, 'no [?loop] generated in ${emit}'
	calls := loop_host_calls(emit)
	assert calls.len == 0, 'evaluator calls inside a [?loop]: ${calls}'
}
