module main

import os
import testenv

// native_effects_io_test.v — cx-private#2047 family A (box-2's design on cx-private#1934,
// issuecomment-6905965808 §1–§2 row A): an impure def compiles native. Its effect calls
// are host sites of the kind 'eff' (the walker's own call, made where the native code
// reaches it, in order); a bail after an effect never re-runs the def. Each case builds a
// program with `cx build --native --native-only` (the strict check of cx-private#2045: a
// def that ran outside native code refuses the build with status 3, naming it), then runs
// the built executable under CX_NATIVE_STRICT=1 and compares its output with the walker's
// (CX_COMPILED_DEFS=0 CX_NATIVE=0), byte for byte. Top-level forms stay the walker's until
// family D compiles the program's top, so the check names defs only.
//
// The cases and the step that turns each green:
//   eff-write 1000       — the seam (the 'eff' kind, the gate, native_try for an effectful
//                          def): green from the seam's commit on
//   concat-mixed 200     — a concat over a string and an int (strings by name, census
//                          item D): green from item D's first commit
//   reverse-complement   — over fasta 10000's output: green with item D's signing —
//                          the compiled tree answers a bundled def's by-name call
//                          (re:find-all's `re-find-all`), so the training run signs its
//                          unit and OUT links it (no unit built at run time)
//   regex-redux          — over fasta 10000's output: its strings and re verbs native with
//                          item D; pending family C (the [par] map's workers make host calls)
//   fasta 1000           — fasta's `write`: pending a call of a function-valued
//                          parameter (`step`, census item J); its tail [?do] compiles
// A case not green yet runs only under CX_TEST_PENDING=1 (it prints a SKIP line naming
// what it waits on otherwise), so the suite stays green while the red is one variable away.

const fixtures = os.join_path(@VMODROOT, 'tests', 'testdata', 'native_effects_io')

struct Run {
	code int
	out  string
	err  string
}

fn sh(cmd string, dir string) Run {
	so := os.join_path(dir, 'out.${os.getpid()}.txt')
	se := os.join_path(dir, 'err.${os.getpid()}.txt')
	r := os.execute('${cmd} > ${os.quoted_path(so)} 2> ${os.quoted_path(se)}')
	out := os.read_file(so) or { '' }
	err := os.read_file(se) or { '' }
	os.rm(so) or {}
	os.rm(se) or {}
	return Run{
		code: r.exit_code
		out:  out
		err:  err
	}
}

fn kit_ok() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn pending(name string, waits string) bool {
	if os.getenv('CX_TEST_PENDING') == '1' {
		return false
	}
	eprintln('SKIP ${name}: pending cx-private#2047 (${waits}); CX_TEST_PENDING=1 runs it')
	return true
}

fn work_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-eff-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	for f in os.ls(fixtures) or { []string{} } {
		os.cp(os.join_path(fixtures, f), os.join_path(dir, f)) or { panic(err) }
	}
	return dir
}

// strict_case builds PROG (in DIR) native-only with ARG and standard input IN ('' for
// none), runs the executable over the same under CX_NATIVE_STRICT=1, and grades it
// against the walker's run of the program
fn strict_case(dir string, prog string, arg string, input string) {
	cx := testenv.cx_bin()
	p := os.join_path(dir, prog)
	out := os.join_path(dir, prog.all_before_last('.cx').replace('.', '-'))
	stdin := if input == '' { '/dev/null' } else { input }
	home := 'env HOME=${os.quoted_path(dir)}'
	w := sh('${home} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} ${arg} < ${os.quoted_path(stdin)}',
		dir)
	assert w.code == 0, '${prog}: the walker exits ${w.code}: ${w.err}'
	b := sh('${home} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- ${arg} < ${os.quoted_path(stdin)}',
		dir)
	assert b.code == 0, '${prog}: the --native-only build exits ${b.code}: ${b.err}'
	assert os.exists(out), '${prog}: the executable is written'
	n := sh('${home} CX_NATIVE_STRICT=1 ${os.quoted_path(out)} ${arg} < ${os.quoted_path(stdin)}',
		dir)
	assert n.code == 0, '${prog}: the executable under the strict check exits ${n.code}: ${n.err}'
	assert !n.err.contains('cx-native: fell back'), '${prog}: ${n.err}'
	assert n.out.len == w.out.len, '${prog}: ${n.out.len} bytes native, ${w.out.len} the walker'
	assert n.out == w.out, '${prog}: the native output differs from the walker\'s'
}

// fasta_input writes fasta N's output (the walker's) to a file in DIR
fn fasta_input(dir string, n int) string {
	cx := testenv.cx_bin()
	f := os.join_path(dir, 'fasta-${n}.txt')
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'fasta.run.cx'))} ${n} > ${os.quoted_path(f)}')
	assert r.exit_code == 0, 'fasta ${n}: ${r.output}'
	return f
}

// the seam: an impure def's effect calls made from native code — io:open, one
// io:write-string per line, io:close, env:write-line — its output the walker's
fn test_an_impure_def_builds_native_and_writes_as_the_walker() {
	if !kit_ok() {
		return
	}
	dir := work_dir('seam')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'eff-write.cx', '1000', '')
}

fn test_fasta_1000_builds_native_only_and_writes_as_the_walker() {
	if !kit_ok() || pending('fasta 1000', 'item J: the step parameter of write, a function value') {
		return
	}
	dir := work_dir('fasta')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'fasta.run.cx', '1000', '')
}

fn test_reverse_complement_over_fasta_10000_builds_native_only() {
	if !kit_ok() {
		return
	}
	dir := work_dir('revcomp')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'reverse-complement.run.cx', '0', fasta_input(dir, 10000))
}

fn test_regex_redux_over_fasta_10000_builds_native_only() {
	if !kit_ok() || pending('regex-redux', 'family C: its [?map … [par]] runs workers over host sites') {
		return
	}
	dir := work_dir('regex')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'regex-redux.run.cx', '0', fasta_input(dir, 10000))
}

// strings by name (census item D): a concat over a string and an int (family C's
// `[$concat 'i' $i]`, refused at its call_b host site) answers in native code
fn test_a_concat_over_a_string_and_an_int_builds_native_only() {
	if !kit_ok() {
		return
	}
	dir := work_dir('concat')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'concat-mixed.cx', '200', '')
}

// cap_case: PROG (an error expected or not) built --native --native-only under
// FLAGS, the executable's exit status, output and first error code equal the
// walker's (CX_NATIVE=0) — a command's effect site acts under the command's
// declared [effects] only (code.md §12.2.7; conformance cmd-002)
fn cap_case(dir string, prog string, flags string) Run {
	cx := testenv.cx_bin()
	p := os.join_path(dir, prog)
	out := os.join_path(dir, prog.all_before_last('.cx'))
	home := 'env HOME=${os.quoted_path(dir)}'
	w := sh('${home} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${flags} ${os.quoted_path(p)} < /dev/null',
		dir)
	b := sh('${home} ${os.quoted_path(cx)} build --native --native-only ${flags} ${os.quoted_path(p)} -o ${os.quoted_path(out)} < /dev/null',
		dir)
	assert b.code == 0, '${prog}: the --native-only build exits ${b.code}: ${b.err}'
	n := sh('${home} CX_NATIVE_STRICT=1 ${os.quoted_path(out)} < /dev/null', dir)
	assert !n.err.contains('cx-native: fell back'), '${prog}: ${n.err}'
	assert n.code == w.code, '${prog}: native exits ${n.code} (${n.out}${n.err}), the walker ${w.code} (${w.out}${w.err})'
	wc := if w.err.contains('cx-err:') { w.err.all_after('cx-err:').all_before(' ').all_before("'") } else { '' }
	nc := if n.err.contains('cx-err:') { n.err.all_after('cx-err:').all_before(' ').all_before("'") } else { '' }
	assert nc == wc, '${prog}: native error ${nc}, the walker ${wc}'
	assert n.out == w.out, '${prog}: native output ${n.out}, the walker ${w.out}'
	return n
}

fn test_a_command_reaching_an_undeclared_effect_refuses_as_the_walker() {
	if !kit_ok() {
		return
	}
	dir := work_dir('cap')
	defer {
		os.rmdir_all(dir) or {}
	}
	for prog in ['cap-own.cx', 'cap-call.cx'] {
		n := cap_case(dir, prog, '--allow-read --allow-random')
		assert n.code != 0 && (n.err + n.out).contains('CXER0271'), '${prog}: refuses CXER0271: ${n.out}${n.err}'
		// and under `cx run` with the native tier on (CX_NATIVE=sync): the
		// command's body is narrowed there too (box-2 on cx-private#1354)
		r := sh('env HOME=${os.quoted_path(dir)} CX_NATIVE=sync ${os.quoted_path(testenv.cx_bin())} --allow-read --allow-random ${os.quoted_path(os.join_path(dir,
			prog))} < /dev/null', dir)
		assert r.code != 0 && (r.err + r.out).contains('CXER0271'), '${prog} under cx run: ${r.out}${r.err}'
	}
}

fn test_a_command_whose_declared_effects_cover_the_site_acts() {
	if !kit_ok() {
		return
	}
	dir := work_dir('capok')
	defer {
		os.rmdir_all(dir) or {}
	}
	n := cap_case(dir, 'cap-acts.cx', '--allow-random')
	assert n.code == 0 && n.out.split_into_lines() == ['36', '37', 'null'], 'acts: ${n.out}${n.err}'
}

// census item J: a [?fn] literal passed to a callee's parameter (fasta's `step`)
// runs native where the callee calls it — eff-step 1000 builds --native-only
fn test_a_lambda_passed_to_a_folding_def_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('step')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'eff-step.cx', '1000', '')
}

// cx-private#2055: fasta built under --native writes byte-equal to the walker
// (CX_NATIVE=0) for n=1000 and n=25000 — on 09a6b35c the built program exited
// 1 with CXER0001 after io:open: write ran native, an effect acted, then a
// site the compiled tree could not finish bailed. Under --native-only the
// build either passes (and the executable writes the walker's bytes) or
// refuses with status 3 naming the defs that fell back — never a program
// error, never other bytes. Not pending: fasta's own native coverage (item J)
// is a separate case.
fn test_fasta_built_native_writes_the_walker_bytes() {
	if !kit_ok() {
		return
	}
	dir := work_dir('fasta2055')
	defer {
		os.rmdir_all(dir) or {}
	}
	cx := testenv.cx_bin()
	p := os.join_path(dir, 'fasta.run.cx')
	home := 'env HOME=${os.quoted_path(dir)}'
	for n in ['1000', '25000'] {
		w := sh('${home} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} ${n} < /dev/null',
			dir)
		assert w.code == 0, 'fasta ${n}: the walker exits ${w.code}: ${w.err}'
		out := os.join_path(dir, 'fasta-${n}')
		b := sh('${home} ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- ${n} < /dev/null',
			dir)
		assert b.code == 0, 'fasta ${n}: cx build --native exits ${b.code}: ${b.err}'
		r := sh('${home} ${os.quoted_path(out)} ${n} < /dev/null', dir)
		assert r.code == 0, 'fasta ${n}: the --native executable exits ${r.code}: ${r.err}'
		assert r.out.len == w.out.len && r.out == w.out, 'fasta ${n}: the --native executable wrote ${r.out.len} bytes other than the walker\'s ${w.out.len}'
		outo := os.join_path(dir, 'fasta-only-${n}')
		bo := sh('${home} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(outo)} -- ${n} < /dev/null',
			dir)
		if bo.code == 0 {
			ro := sh('${home} ${os.quoted_path(outo)} ${n} < /dev/null', dir)
			assert ro.code == 0 && ro.out == w.out, 'fasta ${n}: the --native-only executable exits ${ro.code}, ${ro.out.len} bytes: ${ro.err}'
		} else {
			assert bo.code == 3 && bo.err.contains('cx-native: fell back at ') && !os.exists(outo), 'fasta ${n}: --native-only neither passes nor names a fall: ${bo.code} ${bo.err}'
			assert !bo.err.contains('CXER0001'), 'fasta ${n}: --native-only met a program error: ${bo.err}'
		}
	}
}

// census item L (fasta's cumulative): a [?to-sequence [?zip [?drop 1 [?scan …]] …]]
// compiles — the zip forced by the to-sequence, the scan materialized — and the
// def runs native
fn test_a_zip_over_a_dropped_scan_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('zipscan')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'zip-scan.cx', '0', '')
}

// a pure def's call through the evaluator beside an effect call, its answer read
// opaque (fasta's write: str:slice in its line step) — it can leave the run only
// on an err, an error-class leave, so the unit stays native (cx-private#2047, the
// narrowing of the cx-private#2055 rule)
fn test_a_pure_call_read_opaque_beside_an_effect_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('purehost')
	defer {
		os.rmdir_all(dir) or {}
	}
	strict_case(dir, 'eff-pure-host.cx', '0', '')
}

// fasta's memory row (cx-private#2047): its write folds 416,671 lines at
// N=2,500,000, each made and handed on, so nothing longer than a line need
// live past its step. The native fold kept every step's garbage in the arena:
// at cbf3486c the --native-only executable peaked at 3.12 GB there against
// the walker's 19.4 MB (box-1 macOS arm64). At N=250,000 (41,667 lines) that
// is some 310 MB; the bound, 64 MB, is a few lines' garbage over the
// executable's own floor.
fn test_fasta_native_fold_gives_back_each_line() {
	if !kit_ok() {
		return
	}
	timer := '/usr/bin/time'
	if !os.exists(timer) {
		println('skip: no ${timer} to read the peak resident set')
		return
	}
	dir := work_dir('fastamem')
	defer {
		os.rmdir_all(dir) or {}
	}
	cx := testenv.cx_bin()
	p := os.join_path(dir, 'fasta.run.cx')
	out := os.join_path(dir, 'fasta-only')
	b := sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- 1000 < /dev/null',
		dir)
	assert b.code == 0, 'fasta: the --native-only build exits ${b.code}: ${b.err}'
	flag := $if macos { '-l' } $else { '-v' }
	t := os.execute('env HOME=${os.quoted_path(dir)} ${timer} ${flag} ${os.quoted_path(out)} 250000 < /dev/null 2>&1 > /dev/null')
	assert t.exit_code == 0, 'fasta 250000: the --native-only executable exits ${t.exit_code}: ${t.output}'
	mut peak_kb := i64(0)
	for line in t.output.split_into_lines() {
		l := line.trim_space()
		if l.contains('maximum resident set size') || l.contains('Maximum resident set size') {
			num := l.split(' ').filter(it.len > 0 && it[0].is_digit())
			if num.len > 0 {
				v := num[0].replace(':', '').i64()
				peak_kb = $if macos { v / 1024 } $else { v }
			}
		}
	}
	assert peak_kb > 0, 'no peak resident set in ${t.output}'
	assert peak_kb < 64 * 1024, 'fasta 250000 --native-only peaked at ${peak_kb} KB resident, the bound 64 MB (a few lines over the floor; 3.12 GB at 2,500,000 kept every line)'
}
