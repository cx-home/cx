module main

import os
import time
import testenv

// native_tcc_tier_test.v — cx-private#2050 (#1934 slice 4), the run-time
// native tier's compiler: a `cx run` script's hot pure defs compile with the
// tcc V ships (thirdparty/tcc beside the pinned v, baked into cx as
// cx_tcc_dir or carried in the link kit) and load into the process, with no
// flag; the answers equal the walker's, the checked int arithmetic, the
// square root and the self-call depth included — the three places the
// generated C leaned on the optimizing compiler's builtins and on a
// thread-local, which tcc has none of on macOS. CX_NATIVE_TCC=0 keeps the
// optimizing compiler's build as before, so a box without V's tcc is the
// old tier. The timing bar (tens of milliseconds a unit) is box-p's row; this
// test holds the mechanism and the answers.

// sq: a hot def; pm, pa, ps: one int product, sum and difference each, in a
// loop of one turn so the def turns native (a def that is one operator
// stays on the compiled tree); go makes each hot, and the last calls reach
// the native function with operands that overflow the i64 (the walker's
// answer is the E_MATH_OVERFLOW error value, native bails to it, and the
// run exits 1 on the error value in its result, native or not) and with
// operands whose exact answer is the i64's least or greatest value, or 0
// times the least (no overflow: the written-out checks answer what the
// builtins do); down: a self-recursive def past the native depth bound
// (256) on its last call; root: the square root and the powers
const tcc_program = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def pm (\$k \$m) [\$sum [?for [in \$i [\$range \$k \$k]] [yield [* \$i \$m]]]]]
[?def pa (\$k \$m) [\$sum [?for [in \$i [\$range \$k \$k]] [yield [+ \$m \$i]]]]]
[?def ps (\$k \$m) [\$sum [?for [in \$i [\$range \$k \$k]] [yield [- \$m \$i]]]]]
[?def down (\$n) [?if [= \$n 0] [then 0] [else [+ 1 [\$down [- \$n 1]]]]]]
[?def root (\$x) [+ [\$sqrt \$x] [\$pow 2 10] [\$pow \$x 2]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i] [\$pm \$i 3] [\$pa \$i 5] [\$ps \$i 7] [\$down [% \$i 40]] [\$root [* \$i 1.0e0]]]]] [init 0]]]
{go: [\$go 200], mul: [\$pm 3 4000000000000000000], mulm: [\$pm -1 -9223372036854775808], mulx: [\$pm 2 -4611686018427387904], mulz: [\$pm 0 -9223372036854775808], add: [\$pa 2 9223372036854775806], addx: [\$pa 1 9223372036854775806], addn: [\$pa -2 -9223372036854775807], sub: [\$ps 2 -9223372036854775807], subx: [\$ps 1 -9223372036854775807], subn: [\$ps -1 9223372036854775807], deep: [\$down 300], r: [\$root 2.0e0]}'

fn tcc_run(env string, prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn tcc_home() string {
	dir := os.join_path(os.temp_dir(), 'cx_ntcc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn tcc_in_tree() bool {
	// the front door's V ships the tcc kit (testenv.tcc_kit_dir: tcc.exe and
	// lib/libtcc1.a, the rule the Makefile bakes it in by); a tree without
	// it has nothing to test
	return testenv.tcc_kit_dir() != ''
}

// tcc_mem: the pinned v's tcc carries libtcc, so cx builds units in memory
fn tcc_mem() bool {
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	return os.exists(os.join_path(d, 'lib', 'libtcc.a')) && os.exists(os.join_path(d, 'include', 'libtcc.h'))
}

// tcc_settled waits until HOME's background optimizing builds are done
fn tcc_settled(home string) bool {
	dir := os.join_path(home, '.cache', 'cx-native')
	for _ in 0 .. 1200 {
		// the jobs directory and the units' shards too (cx-core-code#359)
		names := os.walk_ext(dir, '').map(os.file_name(it))
		if !names.any(it.contains('.cc.')) {
			return true
		}
		time.sleep(100 * time.millisecond)
	}
	return false
}

fn test_a_hot_def_compiles_with_the_shipped_tcc_and_answers_as_the_walker() {
	if !tcc_in_tree() {
		// the skip holds only while cx agrees: a cx that builds a unit with
		// tcc in a tree this file skips is red (cx-core-code#338 — the guard
		// and the build's rule must not drift apart in either direction)
		home := tcc_home()
		defer {
			os.rmdir_all(home) or {}
		}
		native := tcc_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1', tcc_program)
		built := native.output.split_into_lines().filter(it.starts_with('cx-native: tcc built '))
		assert built.len == 0, 'this file skips (no tcc kit in the tree) and cx built ${built.len} unit(s) with tcc: ${native.output}'
		tcc_settled(home)
		return
	}
	walker := tcc_run('CX_NATIVE=0', tcc_program)
	assert walker.output.contains('deep: 300') && walker.output.contains('E_MATH_OVERFLOW'), walker.output
	home := tcc_home()
	defer {
		os.rmdir_all(home) or {}
	}
	native := tcc_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1', tcc_program)
	assert native.exit_code == walker.exit_code, native.output
	lines := native.output.split_into_lines()
	built := lines.filter(it.starts_with('cx-native: tcc built '))
	libs := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
	if tcc_mem() {
		// libtcc in cx (cx-private#2088): every unit is built in memory, and
		// no library is written or loaded for it
		assert built.len >= 6 && built.all(it.contains(' in memory ')), 'every unit of the hot defs was built by tcc in memory: ${native.output}'
		assert libs.len == built.len && libs.all(it.ends_with('.tcc in memory')), 'every unit loaded from memory, no library file: ${libs}'
	} else {
		assert built.len >= 6 && built.len == libs.len, 'every unit of the hot defs was built by tcc: ${built.len} of ${libs.len}\n${native.output}'
		assert libs.len > 0 && libs.all(it.ends_with('.tcc.dylib') || it.ends_with('.tcc.so')), 'every library is the tcc build: ${libs}'
	}
	assert lines.any(it.starts_with('cx-native: ran ')), 'a native function answered: ${native.output}'
	assert !lines.any(it.contains('tcc failed')), 'no unit fell to the optimizing compiler: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert lines.filter(it.starts_with('cx-native: bail ')).len >= 7, 'the six overflowing calls and the deep one left native code: ${native.output}'
	for k in ['mul', 'mulm', 'add', 'addn', 'sub', 'subn'] {
		assert native.output.contains("${k}: [err code=cx-err:CXER3000 message='E_MATH_OVERFLOW"), native.output
	}
	assert native.output.contains('mulx: -9223372036854775808, mulz: 0,'), native.output
	assert native.output.contains('addx: 9223372036854775807,'), native.output
	assert native.output.contains('subx: -9223372036854775808,'), native.output
	assert native.output.contains('deep: 300'), native.output
}

fn test_cx_native_tcc_0_keeps_the_optimizing_compilers_build() {
	if !tcc_in_tree() {
		return
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker := tcc_run('CX_NATIVE=0', tcc_program)
	assert walker.output.contains('deep: 300') && walker.output.contains('E_MATH_OVERFLOW'), walker.output
	home := tcc_home()
	defer {
		os.rmdir_all(home) or {}
	}
	native := tcc_run('HOME=${os.quoted_path(home)} CX_NATIVE_TCC=0 CX_NATIVE=sync CX_NATIVE_TRACE=1',
		tcc_program)
	assert native.exit_code == walker.exit_code, native.output
	lines := native.output.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: tcc built ')), 'nothing built by tcc under CX_NATIVE_TCC=0: ${native.output}'
	libs := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
	assert libs.len > 0 && !libs.any(it.contains('.tcc.')), 'the libraries are the optimizing compiler\'s: ${libs}'
	assert lines.any(it.starts_with('cx-native: ran ')), native.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

fn test_a_second_process_loads_the_tcc_library_from_the_cache() {
	if !tcc_in_tree() {
		return
	}
	home := tcc_home()
	defer {
		os.rmdir_all(home) or {}
	}
	first := tcc_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1', tcc_program)
	assert first.output.contains('deep: 300'), first.output
	if tcc_mem() {
		// built in memory, the unit's library in the cache is the optimizing
		// build the first process queued (native_cc_later): wait for it
		assert tcc_settled(home), 'the background builds ended'
	}
	// CX_NATIVE_KEEP keeps every unit source a process writes: a process
	// that finds the library in the cache writes none to build it (the
	// optimizing build queued for the end of a process, <key>.<pid>.cc.c,
	// is native_tcc_cc_later_test's)
	second := tcc_run('HOME=${os.quoted_path(home)} CX_NATIVE_KEEP=1 CX_NATIVE=sync CX_NATIVE_TRACE=1',
		tcc_program)
	assert second.exit_code == first.exit_code, second.output
	kept := (os.ls(os.join_path(home, '.cache', 'cx-native')) or { panic(err) }).filter(it.ends_with('.c') && !it.ends_with('.cc.c'))
	assert kept.len == 0, 'a cached library is loaded with no unit source written: ${kept}'
	lines := second.output.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: tcc built ')), 'the second process built nothing: ${second.output}'
	assert lines.any(it.starts_with('cx-native: ran ')), second.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == first.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}
