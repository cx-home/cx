module main

import os
import time
import testenv

// native_fold_record_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: each of its
// 200,000,000 drawn letters is a step of a fold whose accumulator is the record `{seed: …, text: [$concat
// $line.text LETTER]}`). Native code allocated the record and a fresh copy of the text at every step — a fold that
// grows a text by N one-letter appends copied O(N²) bytes — and released the arena every few lines to give them back.
//
// Now a fold whose accumulator is a record of scalars and strings, and whose step answers a record literal of the
// same keys, keeps the fields in C variables (gen_fold_srec): the record is allocated once after the loop, and a
// string field written [$concat ACC.F X…] is appended in a buffer the fold owns, its capacity doubled when full.
//
// The bars: (1) the built program's answers equal the walker's — for the builder fold, for a step that also keeps
// the text of the step before (an earlier step's text must stay what it was), for a record of scalars only;
// (2) a fold of 200,000 one-letter appends takes at most 10x (plus 150 ms) the time of one of 20,000 (linear: 10x;
// the copying fold took 400x and more).

const fr_build = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def build (\$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$st \$i)
    [?let [= \$s [% [+ [* \$st.seed 3877] 29573] 139968]]
      {seed: \$s, text: [\$concat \$st.text [?if [> \$s 69984] [then "a"] [else "b"]]]}]]]
    [init {seed: 42, text: \'\'}]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [= \$r [\$build \$n]]
  [out n=[\$str:length \$r.text] seed=\$r.seed head=[\$str:slice \$r.text 1 [\$min 40 \$n]]]]
'

const fr_trail = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def trail (\$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$st \$i)
    {text: [\$concat \$st.text [?if [= [% \$i 3] 0] [then "x"] [else "y"]]], prev: \$st.text, n: [+ \$st.n 1]}]]
    [init {text: \'\', prev: \'\', n: 0}]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [= \$r [\$trail \$n]]
  [out n=\$r.n text=[\$str:length \$r.text] prev=[\$str:length \$r.prev] same=[= \$r.text [\$concat \$r.prev [?if [= [% \$n 3] 0] [then "x"] [else "y"]]]] tail=[\$str:slice \$r.text [\$max 1 [- \$n 30]] \$n]]]
'

const fr_nums = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def nums (\$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$st \$i)
    {a: [+ \$st.a \$i], b: [* 0.5e0 [+ \$st.b 1.0e0]], odd: [= [% \$i 2] 1]}]]
    [init {a: 0, b: 0.0e0, odd: false}]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [= \$r [\$nums \$n]]
  [out a=\$r.a b=\$r.b odd=\$r.odd]]
'

fn fr_cc() bool {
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

fn fr_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-fold-record-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'build.cx'), fr_build) or { panic(err) }
	os.write_file(os.join_path(dir, 'trail.cx'), fr_trail) or { panic(err) }
	os.write_file(os.join_path(dir, 'nums.cx'), fr_nums) or { panic(err) }
	return dir
}

// fr_walker: the walker's answer for NAME over N
fn fr_walker(dir string, name string, n int) string {
	cx := testenv.cx_bin()
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${name}.cx ${n}')
	assert r.exit_code == 0, 'walker ${name} ${n}: exits ${r.exit_code}: ${r.output}'
	return r.output
}

// fr_build_out: NAME built natively (--native-only, trained on 3000)
fn fr_build_out(dir string, name string) string {
	cx := testenv.cx_bin()
	out := os.join_path(dir, '${name}-native')
	b := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${name}.cx -o ${os.quoted_path(out)} -- 3000 2>&1')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// fr_run: OUT's answer for N under CX_NATIVE_STRICT=top, and its wall time in ms
fn fr_run(dir string, out string, n int) (string, i64) {
	so := os.join_path(dir, 'ans-${os.base(out)}-${n}.txt')
	t0 := time.sys_mono_now()
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top ${os.quoted_path(out)} ${n} 2>&1 > ${os.quoted_path(so)}')
	d := i64(time.sys_mono_now() - t0) / 1_000_000
	assert r.exit_code == 0, '${out} ${n}: exits ${r.exit_code}: ${r.output}'
	assert !r.output.contains('cx-native: fell back'), '${out} ${n}: ${r.output}'
	return os.read_file(so) or { '' }, d
}

fn test_a_fold_growing_a_text_field_answers_the_walkers_answer() {
	if !fr_cc() {
		return
	}
	dir := fr_dir('answers')
	defer {
		os.rmdir_all(dir) or {}
	}
	build := fr_build_out(dir, 'build')
	for n in [1, 2, 65, 5000] {
		a, _ := fr_run(dir, build, n)
		w := fr_walker(dir, 'build', n)
		assert w.contains('n=${n} '), 'walker build ${n}: ${w}'
		assert a == w, 'build ${n}: the built program answers ${a}, the walker ${w}'
	}
	// the step keeps the text of the step before: every step's text its own
	trail := fr_build_out(dir, 'trail')
	for n in [1, 3, 64, 65, 50000] {
		a, _ := fr_run(dir, trail, n)
		w := fr_walker(dir, 'trail', n)
		assert w.contains('same=true') && w.contains('text=${n} '), 'walker trail ${n}: ${w}'
		assert a == w, 'trail ${n}: the built program answers ${a}, the walker ${w}'
	}
	nums := fr_build_out(dir, 'nums')
	for n in [1, 1000] {
		a, _ := fr_run(dir, nums, n)
		w := fr_walker(dir, 'nums', n)
		assert a == w, 'nums ${n}: the built program answers ${a}, the walker ${w}'
	}
}

fn test_a_fold_growing_a_text_field_copies_it_once() {
	if !fr_cc() {
		return
	}
	dir := fr_dir('cost')
	defer {
		os.rmdir_all(dir) or {}
	}
	build := fr_build_out(dir, 'build')
	mut small := i64(max_i64)
	mut large := i64(max_i64)
	for _ in 0 .. 3 {
		a, t := fr_run(dir, build, 20000)
		assert a.contains('n=20000 '), 'build 20000: ${a}'
		if t < small {
			small = t
		}
	}
	for _ in 0 .. 2 {
		a, t := fr_run(dir, build, 200000)
		assert a.contains('n=200000 '), 'build 200000: ${a}'
		if t < large {
			large = t
		}
	}
	assert large <= 10 * small + 150, '200,000 one-letter appends take ${large} ms, 20,000 take ${small} ms (bar: 10x + 150 ms)'
}
