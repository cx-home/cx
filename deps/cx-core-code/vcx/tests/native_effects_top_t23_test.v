module main

import os
import testenv

// native_effects_top_t23_test.v — cx-private#1934 family D, shapes T2 and T3 (box-p native-4's plan,
// cx-private#1354 06:19 ET 11-20; split: native-seat takes the mechanism, the exit and T1 in
// native_effects_top_test.v, core-seat T2/T3 here, box-p T4/T5). Under CX_NATIVE_STRICT=top the
// executable refuses (status 3) at the first form that runs on the walker, top-level forms
// included. Each benchmark's run.cx is lib lines plus one [?do]; its top must run native too:
//   T2 — main over the whole of standard input, written back: reverse-complement and regex-redux,
//        [?do [$io:write-file "/dev/stdout" [$s:main [$io:read-file "/dev/stdin"]]] [$env:exit 0]]
//   T3 — the module's own impure writer: fasta, [?do [$s:write "/dev/stdout" [$str:to-int …]] [$env:exit 0]]
// Each case builds with `cx build --native --native-only`, runs the executable under
// CX_NATIVE_STRICT=top and compares it with the walker (CX_COMPILED_DEFS=0 CX_NATIVE=0) byte for byte.
// Red until the top form compiles (exit 3: 'a top-level form at L:C … ran on the walker').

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

fn work_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-top23-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	for f in os.ls(fixtures) or { []string{} } {
		os.cp(os.join_path(fixtures, f), os.join_path(dir, f)) or { panic(err) }
	}
	return dir
}

// top_case builds PROG native-only with ARG and standard input IN ('' for none), runs the
// executable under CX_NATIVE_STRICT=top and grades it against the walker's run
fn top_case(dir string, prog string, arg string, input string) {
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
	n := sh('${home} CX_NATIVE_STRICT=top ${os.quoted_path(out)} ${arg} < ${os.quoted_path(stdin)}',
		dir)
	assert n.code == 0, '${prog}: under CX_NATIVE_STRICT=top the executable exits ${n.code}: ${n.err}'
	assert !n.err.contains('fell back'), '${prog}: ${n.err}'
	assert n.out == w.out, '${prog}: ${n.out.len} bytes native, ${w.out.len} the walker; the outputs differ'
}

fn fasta_input(dir string, n int) string {
	cx := testenv.cx_bin()
	f := os.join_path(dir, 'fasta-${n}.txt')
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'fasta.run.cx'))} ${n} > ${os.quoted_path(f)}')
	assert r.exit_code == 0, 'fasta ${n}: ${r.output}'
	return f
}

fn test_t2_reverse_complement_top_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('revcomp')
	defer {
		os.rmdir_all(dir) or {}
	}
	top_case(dir, 'reverse-complement.run.cx', '0', fasta_input(dir, 10000))
}

fn test_t2_regex_redux_top_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('regex')
	defer {
		os.rmdir_all(dir) or {}
	}
	top_case(dir, 'regex-redux.run.cx', '0', fasta_input(dir, 10000))
}

fn test_t3_fasta_top_runs_native() {
	if !kit_ok() {
		return
	}
	dir := work_dir('fasta')
	defer {
		os.rmdir_all(dir) or {}
	}
	top_case(dir, 'fasta.run.cx', '1000', '')
}
