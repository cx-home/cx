module main

import os
import testenv

// native_kind_of_test.v — cx-private#2047 (the cx pivots queries' checksum
// cell, cb-cell): `[$kind-of V]` and `[$is-kind V K]` run on the compiled tree,
// and in native code the kind of a value of a native shape (an int, a float, a
// bool, a text) is known where it is generated: a comparison of it with a
// keyword literal is a constant, and an [?if] over a constant generates its
// taken branch only. On merged head e81047d88 (core d3e5e7b) cb-cell had no
// compiled tree ('cx-compiled: refused (v) at cx.ProgramCall kind-of'), so
// every query's cb-out listed, with CB_CK=1, 'ran on the walker (no compiled
// tree)' and its checksum fold 'a node the native subset has no arm for ran
// on the compiled tree'. Built with `cx build --native --native-only` each
// program writes an executable and answers the walker's answer under
// CX_NATIVE_STRICT=list (and =top), the variable set and unset.

fn nko_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// nko_check: SRC's walker answer under each of ENVS is WANTS' (CX_NATIVE=0's
// too); built --native-only (the training run under ENVS[0]) it answers the
// same under CX_NATIVE_STRICT=list and =top with no fallback
fn nko_check(name string, src string, envs []string, wants []string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nko-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	for i, e in envs {
		walker := os.execute('env ${e} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert walker.exit_code == 0, '${name} walker [${e}]: ${walker.output}'
		assert walker.output.trim_space() == wants[i], '${name} walker [${e}] ${walker.output}'
		interp := os.execute('env ${e} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert interp.exit_code == 0, '${name} CX_NATIVE=0 [${e}]: ${interp.output}'
		assert interp.output.trim_space() == wants[i], '${name} CX_NATIVE=0 [${e}] ${interp.output}'
	}
	if !nko_kit() {
		return
	}
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env ${envs[0]} HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	for i, e in envs {
		for mode in ['list', 'top'] {
			errf := os.join_path(dir, 'strict.err')
			run := os.execute("perl -e 'alarm 120; exec @ARGV' env ${e} HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=${mode} ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
			list := os.read_file(errf) or { '' }
			assert !list.contains('fell back'), '${name} [${e}] strict=${mode} fell back: ${list}'
			assert run.exit_code == 0, '${name} [${e}] strict=${mode}: ${run.output} ${list}'
			assert run.output.trim_space() == wants[i], '${name} [${e}] strict=${mode} native ${run.output} vs walker ${wants[i]}'
		}
	}
}

// the pivots queries' date and cell helpers, as each query writes them
const nko_helpers = "
[?lib 'cx-stdlib/strings' as=cbs]
[?lib 'cx-stdlib/math' as=cbmath]
[?def cb-days (\$s) [?let [= \$y0 [cast [\$cbs:slice \$s 1 4] :int]] [= \$m [cast [\$cbs:slice \$s 6 7] :int]] [= \$d [cast [\$cbs:slice \$s 9 10] :int]]
    [= \$y [?if [<= \$m 2] [then [- \$y0 1]] [else \$y0]]]
    [= \$era [\$cbmath:floor-div \$y 400]]
    [= \$yoe [- \$y [* \$era 400]]]
    [= \$doy [+ [\$cbmath:floor-div [+ [* 153 [?if [> \$m 2] [then [- \$m 3]] [else [+ \$m 9]]]] 2] 5] [- \$d 1]]]
    [= \$doe [- [+ [* \$yoe 365] [\$cbmath:floor-div \$yoe 4] \$doy] [\$cbmath:floor-div \$yoe 100]]]
  [- [+ [* \$era 146097] \$doe] 719468]]]
[?def cb-isdate (\$s) [and [= [\$string-length \$s] 10] [= [\$cbs:slice \$s 5 5] \"-\"] [= [\$cbs:slice \$s 8 8] \"-\"]]]
[?def cb-cell (\$v) [?let [= \$k [\$kind-of \$v]]
  [?if [= \$k :string] [then [?if [\$cb-isdate \$v] [then [cast [\$cb-days \$v] :float]] [else [cast [\$string-length \$v] :float]]]]
   [else [?if [= \$k :float] [then \$v] [else [?if [= \$k :int] [then [cast \$v :float]] [else [?if [= \$k :decimal] [then [cast \$v :float]] [else 0.0e0]]]]]]]]]]
"

// cb-cell over each kind it reads: a date text (its days), another text (its
// length), a float, an int (cast), a bool (0)
fn test_cb_cell_over_every_native_kind_runs_native() {
	nko_check('cell', nko_helpers + "
[?def main (\$d \$s \$f \$i \$b) [+ [\$cb-cell \$d] [\$cb-cell \$s] [\$cb-cell \$f] [\$cb-cell \$i] [\$cb-cell \$b]]]
[\$main '1996-03-13' 'N' 2.5e0 7 true]
", [''], ['9.5785e3'])
}

// kind-of's answer itself, of each native kind and of an opaque value (null),
// and is-kind of two kinds
fn test_kind_of_and_is_kind_answer_the_walkers_kind() {
	nko_check('kinds', "
[?def k (\$v) [\$kind-of \$v]]
[?def isk (\$v \$w) [and [\$is-kind \$v :int] [not [\$is-kind \$w :int]]]]
[?def main (\$i \$f \$s \$b) {i: [\$k \$i], f: [\$k \$f], s: [\$k \$s], b: [\$k \$b], d: [\$k null], ik: [\$isk \$i \$f]}]
[\$main 7 2.5e0 'x' false]
", [''], ['{i: :int, f: :float, s: :string, b: :bool, d: :null, ik: true}'])
}

// cb-out itself over records of text, date, float and int fields: the
// checksum fold (CB_CK=1) and the timed rounds' line (CB_CK unset)
fn test_pivots_cb_out_over_records_runs_native() {
	nko_check('cbout', "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=cbmap]
" + nko_helpers + "
[?def cb-ck (\$rows) [?str \"{[\$count \$rows]} {[?reduce \$rows [using [?fn (\$a \$r) [+ \$a [?reduce [\$cbmap:values \$r] [using [?fn (\$b \$v) [+ \$b [\$cb-cell \$v]]]] [init 0.0e0]]]]] [init 0.0e0]]}\"]]
[?def cb-out impure (\$rows) [?if [= [\$env:var-or-default \"CB_CK\" \"0\"] \"1\"] [then [\$cb-ck \$rows]] [else [?str \"{[\$count \$rows]} -\"]]]]
[?def main impure (\$n) [\$cb-out ({flag: 'A', day: '1995-06-17', qty: 1.5e0, cnt: \$n}, {flag: 'N', day: '1998-12-01', qty: 2.25e0, cnt: [+ \$n 1]})]]
[\$main 3]
", ['CB_CK=1', 'CB_CK=0'], ["'2 1.987175e4'", "'2 -'"])
}
