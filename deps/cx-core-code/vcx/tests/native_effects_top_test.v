module main

import os
import testenv

// native_effects_top_test.v — cx-private#1934 / cx-private#2046 family D (the design
// native-effects-design-1115 §1 'The top-level program form'): a program's top-level form
// runs in native code in the built executable. Each non-declaration top form compiles as its
// own no-parameter impure body (ruling TOP-R1), the training run of `cx build --native` signs
// it after the walker ran it — at the form's end, or inside [$env:exit] when the form exits
// the process (TOP-R2: every benchmark run.cx ends in [$env:exit 0]) — and the executable
// links it from the image and runs it natively; a form it cannot run natively runs on the
// walker, named under CX_NATIVE_STRICT=top with the reason its native run declined.
//
// Red before family D: every case below exits 3 under CX_NATIVE_STRICT=top with
// 'fell back at a top-level form at L:C: ran on the walker' — no native attempt was made.
//
//   t1-exit    — the T1 shape of binary-trees, fannkuch-redux, n-body, pi-digits and
//                spectral-norm: [?do [$io:write-file "/dev/stdout" [$main [$str:to-int
//                [$nth [$env:argv] 2]]]] [$env:exit 0]], at the training run's N and another
//   t1-end     — the same form with no [$env:exit]: the form ends, then the program
//   floor      — a plain call form, [$sq 7], its value the program's output
//   honest     — a form the training run never reached (the first form exits there) is not
//                in the image: it runs on the walker, and CX_NATIVE_STRICT=top names it with
//                that reason (status 3); CX_NATIVE_STRICT=1 does not check the top (TOP-R3)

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

struct Built {
	dir string
	src string
	exe string
}

// build writes SRC as NAME.cx in a fresh directory and builds it --native --native-only
// with the training run's argument ARG
fn build(name string, src string, arg string) Built {
	dir := os.join_path(os.temp_dir(), 'cx-native-top-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, src) or { panic(err) }
	exe := os.join_path(dir, name)
	cx := testenv.cx_bin()
	b := sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(exe)} -- ${arg} < /dev/null',
		dir)
	assert b.code == 0, '${name}: the --native-only build exits ${b.code}: ${b.err}'
	assert os.exists(exe), '${name}: the executable is written'
	return Built{
		dir: dir
		src: p
		exe: exe
	}
}

fn walker(b Built, arg string) Run {
	cx := testenv.cx_bin()
	w := sh('env HOME=${os.quoted_path(b.dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(b.src)} ${arg} < /dev/null',
		b.dir)
	assert w.code == 0, 'the walker exits ${w.code}: ${w.err}'
	return w
}

fn out_run(b Built, strict string, arg string) Run {
	return sh('env HOME=${os.quoted_path(b.dir)} CX_NATIVE_STRICT=${strict} ${os.quoted_path(b.exe)} ${arg} < /dev/null',
		b.dir)
}

// native_top: under CX_NATIVE_STRICT=top the executable exits 0, names no fall, and writes
// the walker's output byte for byte
fn native_top(name string, b Built, arg string) {
	w := walker(b, arg)
	for strict in ['top', 'list'] {
		n := out_run(b, strict, arg)
		assert n.code == 0, '${name} ${arg} (CX_NATIVE_STRICT=${strict}): exits ${n.code}: ${n.err}'
		assert !n.err.contains('cx-native: fell back'), '${name} ${arg}: ${n.err}'
		assert n.out == w.out, '${name} ${arg}: native ${n.out} the walker ${w.out}'
	}
}

const libs = "[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/strings' as=str]\n"

const main_def = '[?def main (\$n)
  [?let [= \$t [?loop [= \$i 0] [= \$acc 0]
                [?if [= \$i \$n] [then [break \$acc]] [else [continue [+ \$i 1] [+ \$acc [* \$i \$i]]]]]]]
    [\$str:format "sum of squares below {}: {}\\n" (\$n, \$t)]]]
'

fn test_t1_top_form_with_exit_runs_native() {
	if !kit_ok() {
		return
	}
	src := libs + main_def +
		'[?do [\$io:write-file "/dev/stdout" [\$main [\$str:to-int [\$nth [\$env:argv] 2]]]]\n     [\$env:exit 0]]\n'
	b := build('t1-exit', src, '5')
	native_top('t1-exit', b, '5')
	native_top('t1-exit', b, '9')
	os.rmdir_all(b.dir) or {}
}

fn test_t1_top_form_ending_normally_runs_native() {
	if !kit_ok() {
		return
	}
	src := libs + main_def +
		'[?do [\$io:write-file "/dev/stdout" [\$main [\$str:to-int [\$nth [\$env:argv] 2]]]]]\n'
	b := build('t1-end', src, '5')
	native_top('t1-end', b, '5')
	native_top('t1-end', b, '9')
	os.rmdir_all(b.dir) or {}
}

fn test_a_call_form_runs_native() {
	if !kit_ok() {
		return
	}
	b := build('floor', '[?def sq (\$x) [* \$x 20]]\n[\$sq 7]\n', '')
	native_top('floor', b, '')
	os.rmdir_all(b.dir) or {}
}

fn test_a_form_not_in_the_image_is_named_under_top() {
	if !kit_ok() {
		return
	}
	src := libs +
		'[?do [\$io:write-file "/dev/stdout" "first\\n"]\n     [?if [= [\$nth [\$env:argv] 2] "stop"] [then [\$env:exit 0]] [else null]]]\n' +
		'[?do [\$io:write-file "/dev/stdout" "second\\n"]]\n'
	b := build('honest', src, 'stop')
	w := walker(b, 'go')
	n := out_run(b, 'top', 'go')
	assert n.code == 3, 'honest: a form the training run never reached exits 3 under top: ${n.code} ${n.err}'
	assert n.err.contains('cx-native: fell back at a top-level form at 6:1'), n.err
	assert n.err.contains('not in the image'), n.err
	assert !n.err.contains('top-level form at 4:1'), 'the first form ran native: ${n.err}'
	assert n.out == w.out, 'honest: native ${n.out} the walker ${w.out}'
	s := out_run(b, '1', 'go')
	assert s.code == 0, 'honest: CX_NATIVE_STRICT=1 does not check the top: ${s.code} ${s.err}'
	assert s.out == w.out
	os.rmdir_all(b.dir) or {}
}
