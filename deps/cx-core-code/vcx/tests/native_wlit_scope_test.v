module main

import os
import testenv

// native_wlit_scope_test.v — https://github.com/cx-home/cx-private/issues/2101 (the burst-write row's cx arm,
// store-compare/burst-cx.cx: a `cx build --native` program whose impure `writer`, run under [?async], calls a
// library def between two [$time:monotonic-now] calls; the library def answers an element literal whose hole calls
// a sibling def of that library — burst-lib.cx's `row`, `[status [$status-of $i]]`).
//
// The native unit of `writer` inlines `row`, and the literal is a 'wlit' host site: the walker's own eval_literal
// over the holes' values. The site evaluated it in the CALLER's env, where the library's sibling has no closure, so
// the literal answered an err and the site left the run — after an effect call had acted, which the run refuses:
//
//   CXER0001 internal: the native run of `writer` stopped after the effect call `time:monotonic-now` at host 2
//   (wlit ) (cx-private#2047) — refused rather than run its effects again
//
// under CXER0240 at the [?await-all]. The compiled tree's exec_wlit had the same miss and bailed to the walker on
// every call of the def. Now a .wlit of a def of another scope is evaluated in that def's own scope, as the walker's
// call of the def evaluates it (wlit_eval_scoped).
//
// The caller's env resolved more than nothing: a program that defines a def of the sibling's name had ITS def called
// from the library's literal on the compiled tree and in native code (`[status MAIN]`), where the walker calls the
// library's own (`[status paid]`) — one program, two answers by tier.
//
// The bar: the built program answers what the walker answers, under CX_NATIVE_STRICT=list with no def fallen back, for the
// [?async] shape of the issue and for the plain call; the same program on the compiled tree and through the JIT
// answers the walker's answer too, and so does a program that defines a def of the sibling's name.

const wls_lib = '[?def status-of scope=public (\$i) [?if [= [\$mod \$i 3] 0] [then "paid"] [else "open"]]]
[?def mine scope=public (\$n \$w \$k) [?to-sequence [?for [in \$i [\$range 1 \$n]] [where [= [\$mod \$i \$w] \$k]] [yield \$i]]]]
[?def row scope=public (\$i)
  [row id=[\$string \$i] [customer [\$concat "c" [\$string [\$mod \$i 9973]]]]
       [total [\$concat [\$string [\$mod [* \$i 37] 100000]] "." [\$string [\$mod \$i 100]]]] [status [\$status-of \$i]]
       [updated_at "2026-10-25T00:00:00Z"]]]
'

// the issue's shape: W writers under [?async], each an effect call, the library row, an effect call
const wls_async = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/time\' as=time]
[?lib \'cx-stdlib/array\' as=array]
[?lib \'./wls-lib.cx\' as=b]
[?def writer impure (\$n \$w \$k)
  [?to-array [?for [in \$i [\$b:mine \$n \$w \$k]]
    [yield [?let [= \$t0 [\$time:monotonic-now]] [= \$r [\$string [\$b:row \$i]]] [= \$d [- [\$time:monotonic-now] \$t0]]
      [?if [>= \$d 0] [then \$r] [else "clock"]]]]]]]
[?let [= \$argv [?to-sequence [\$env:argv]]]
      [= \$n [\$str:to-int [\$nth \$argv 2]]]
      [= \$w [\$str:to-int [\$nth \$argv 3]]]
      [= \$fs [?to-array [?for [in \$k [\$range 0 [- \$w 1]]] [yield [?async [\$writer \$n \$w \$k]]]]]]
      [= \$rows [\$array:flatten [?to-array [?await-all \$fs]]]]
  [arm ops=[\$count \$rows] rows=[\$str:join [?to-sequence [?for [in \$r \$rows] [yield \$r]]] " "]]]
'

// the same writer called in place
const wls_plain = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/time\' as=time]
[?lib \'./wls-lib.cx\' as=b]
[?def writer impure (\$n \$w \$k)
  [?to-array [?for [in \$i [\$b:mine \$n \$w \$k]]
    [yield [?let [= \$t0 [\$time:monotonic-now]] [= \$r [\$string [\$b:row \$i]]] [= \$d [- [\$time:monotonic-now] \$t0]]
      [?if [>= \$d 0] [then \$r] [else "clock"]]]]]]]
[?let [= \$argv [?to-sequence [\$env:argv]]]
      [= \$n [\$str:to-int [\$nth \$argv 2]]]
      [= \$rows [\$writer \$n 1 0]]
  [arm ops=[\$count \$rows] rows=[\$str:join [?to-sequence [?for [in \$r \$rows] [yield \$r]]] " "]]]
'

// a program whose own def has the name of the library's sibling: the library's row calls the library's
const wls_clash = '[?lib \'./wls-lib.cx\' as=b]
[?def status-of (\$i) "MAIN"]
[?def rows (\$n) [?to-array [?for [in \$i [\$range 1 \$n]] [yield [\$b:row \$i]]]]]
[out own=[\$status-of 3] [\$b:row 3] [\$rows 4]]
'

fn wls_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make build-vcx-kit)')
		return false
	}
	return true
}

fn wls_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-wlit-scope-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'wls-lib.cx'), wls_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'async.cx'), wls_async) or { panic(err) }
	os.write_file(os.join_path(dir, 'plain.cx'), wls_plain) or { panic(err) }
	os.write_file(os.join_path(dir, 'clash.cx'), wls_clash) or { panic(err) }
	return dir
}

// wls_cx: the program NAME run by cx under ENV with ARGS, its output
fn wls_cx(dir string, envs string, name string, args string) string {
	cx := testenv.cx_bin()
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${envs} ${os.quoted_path(cx)} --allow-all ${name}.cx ${args}')
	assert r.exit_code == 0, '${name} ${args} (${envs}): exits ${r.exit_code}: ${r.output}'
	return r.output
}

// wls_built: NAME built natively over the training arguments TRAIN, then run with ARGS under CX_NATIVE_STRICT=list (every
// def that left native code is named; the program's top-level form, a [?let] over [?async] / [\$env:argv], is the walker's)
fn wls_built(dir string, name string, train string, args string) string {
	cx := testenv.cx_bin()
	out := os.join_path(dir, '${name}-native')
	b := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all ${name}.cx -o ${os.quoted_path(out)} -- ${train} 2>&1')
	assert b.exit_code == 0, '${name}: the --native build exits ${b.exit_code}: ${b.output}'
	so := os.join_path(dir, '${name}.out')
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)} ${args} 2>&1 > ${os.quoted_path(so)}')
	ans := os.read_file(so) or { '' }
	assert r.exit_code == 0, '${name} ${args}: the built program exits ${r.exit_code}: ${r.output} ${ans}'
	assert !r.output.contains('cx-native: fell back'), '${name} ${args}: ${r.output}'
	return ans
}

fn test_a_built_async_writer_reads_a_library_row_past_an_effect_call() {
	if !wls_cc() {
		return
	}
	dir := wls_dir('async')
	defer {
		os.rmdir_all(dir) or {}
	}
	w := wls_cx(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', 'async', '400 4')
	assert w.contains('ops=400') && w.contains('paid2026-10-25') && w.contains('open2026-10-25'), 'walker: ${w#[..300]}'
	n := wls_built(dir, 'async', '2000 4', '400 4')
	assert n == w, 'async 400 4: the built program answers ${n#[..300]}, the walker ${w#[..300]}'
}

fn test_a_built_writer_called_in_place_reads_a_library_row_past_an_effect_call() {
	if !wls_cc() {
		return
	}
	dir := wls_dir('plain')
	defer {
		os.rmdir_all(dir) or {}
	}
	w := wls_cx(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', 'plain', '300')
	assert w.contains('ops=300') && w.contains('paid2026-10-25') && w.contains('open2026-10-25'), 'walker: ${w#[..300]}'
	n := wls_built(dir, 'plain', '2000', '300')
	assert n == w, 'plain 300: the built program answers ${n#[..300]}, the walker ${w#[..300]}'
}

fn test_the_compiled_tree_and_the_jit_answer_the_walkers_row() {
	dir := wls_dir('tiers')
	defer {
		os.rmdir_all(dir) or {}
	}
	w := wls_cx(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', 'plain', '300')
	c := wls_cx(dir, 'CX_NATIVE=0', 'plain', '300')
	assert c == w, 'the compiled tree answers ${c#[..300]}, the walker ${w#[..300]}'
	j := wls_cx(dir, 'CX_NATIVE=sync', 'plain', '300')
	assert j == w, 'the JIT answers ${j#[..300]}, the walker ${w#[..300]}'
}

fn test_a_library_literal_calls_the_librarys_sibling_not_the_callers_def_of_that_name() {
	dir := wls_dir('clash')
	defer {
		os.rmdir_all(dir) or {}
	}
	w := wls_cx(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', 'clash', '')
	assert w.contains('own=MAIN') && w.contains('[status paid]') && w.contains('[status open]')
		&& !w.contains('[status MAIN]'), 'walker: ${w}'
	c := wls_cx(dir, 'CX_NATIVE=0', 'clash', '')
	assert c == w, 'the compiled tree answers ${c}, the walker ${w}'
	j := wls_cx(dir, 'CX_NATIVE=sync', 'clash', '')
	assert j == w, 'the JIT answers ${j}, the walker ${w}'
}
