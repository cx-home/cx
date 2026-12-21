module main

import os
import testenv

// native_effects_top_par_test.v — cx-private#1934 / cx-private#2046 family D, binary-trees'
// top-level form: [?do [$io:write-file "/dev/stdout" [$main …]] [$env:exit 0]] with main
// inlined into the top unit, and main [?splice]s a [par] map over a [?let]-bound array whose
// body loops (binary-trees' depth lines: [?map $depths [using [$depth-line $deepest _]] [par]]).
// Main alone runs native ('map as a loop', the evaluator's par_map as the fallback above the
// [par] bound). In the top unit the same map sits beside io:write-file, an effect call, and
// its par_map fallback is a compiled-tree site that may leave the run after an effect acted
// (cx-private#2055), so the whole top unit was refused: 'fell back at a top-level form at 7:1:
// ran on the walker: refused at an effect call beside a compiled-tree node (to_seq array)'
// (d2-t1934b, the ten under CX_NATIVE_STRICT=top). In a unit with an effect call the map takes
// the shape a map with an effect in its body already takes: the native parallel loop above the
// bound, the serial native loop as its fallback, no compiled-tree site.
//
//   below  — the map's source below the [par] bound (binary-trees at n=10: four depths)
//   above  — built with CX_NATIVE_MAP_PAR_MIN=1, so the native parallel loop runs
//   both under CX_NATIVE_STRICT=top and =list: exit 0, no fall, the walker's output byte for byte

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
// with the training run's argument ARG, under the environment BENV (CX_NATIVE_MAP_PAR_MIN: the
// [par] bound is read when the unit is generated)
fn build(name string, src string, arg string, benv string) Built {
	dir := os.join_path(os.temp_dir(), 'cx-native-toppar-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, src) or { panic(err) }
	exe := os.join_path(dir, name)
	cx := testenv.cx_bin()
	b := sh('env HOME=${os.quoted_path(dir)} ${benv} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(exe)} -- ${arg} < /dev/null',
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

// binary-trees' shape: a looping line per item, [?splice]d from a [par] map over a bound array
const bt_defs = '[?def line (\$k \$d)
  [?let [= \$s [\$sum [?for [in \$_ [\$range 1 [+ \$k \$d]]] [yield [* \$_ \$_]]]]]
    [?str "{\$d}\\t squares: {\$s}"]]]
[?def main (\$n)
  [?let [= \$ds [\$range 1 \$n]]
    [\$str:join ("head",
                [?splice [?map \$ds [using [\$line \$n _]] [par]]],
                [?str "tail {\$n}"],
                \'\')
               "\\n"]]]
'

const bt_top = '[?do [\$io:write-file "/dev/stdout" [\$main [\$str:to-int [\$nth [\$env:argv] 2]]]]\n     [\$env:exit 0]]\n'

fn test_top_form_with_a_spliced_par_map_below_the_bound_runs_native() {
	if !kit_ok() {
		return
	}
	b := build('below', libs + bt_defs + bt_top, '4', '')
	native_top('below', b, '4')
	native_top('below', b, '7')
	os.rmdir_all(b.dir) or {}
}

fn test_top_form_with_a_spliced_par_map_above_the_bound_runs_native() {
	if !kit_ok() {
		return
	}
	b := build('above', libs + bt_defs + bt_top, '5', 'CX_NATIVE_MAP_PAR_MIN=1')
	native_top('above', b, '5')
	native_top('above', b, '8')
	os.rmdir_all(b.dir) or {}
}
