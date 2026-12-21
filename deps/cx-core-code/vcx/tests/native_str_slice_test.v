module main

import os
import time
import testenv

// native_str_slice_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: the ALU section
// cuts each of its 833,334 lines out of the 574-letter doubled repeat with [$str:slice $twice FROM TO]). Native
// code had no str:slice of its own: the call left for the evaluator at a host site, the text was made a node again
// at every call (so the long-string index, kept by the text's address, was built again at every call), the slice
// came back opaque and the [$concat … "\n"] over it left native code too — box-2 sample of fasta 25M native, 17 %
// of the run under these two calls.
//
// Now [$str:slice S A B] over a string and two ints is native code (gen_builtin's 'str-slice' arm, reached from
// the strings module's forwarding def): the code points A..B, 1-based and inclusive, clamped as the walker clamps
// them (str_slice_text) — the bytes between when the first B bytes are ASCII, the lead bytes counted otherwise.
//
// The bars: (1) the built program's slices equal the walker's — ASCII and non-ASCII texts, short and long, starts
// below 1, ends past the text, an end before its start, the empty text; (2) 1,000,000 slices of a 574-letter text
// take at most 4x (plus 100 ms) the time of 1,000,000 native [$concat] calls of two short strings.

const ss_cuts = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?const ascii [\$concat \'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG\' \'GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA\' \'CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT\']]
[?const uni \'héllo wörld ☃ 𝄞 ende\']
[?const long [\$concat \'αβγδε ζηθικ λμνξο πρστυ φχψω — \' \'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG\' \' ☃ 𝄞 \' \'GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA\' \' ende\']]
[?def cuts (\$s \$n)
  [?reduce [\$range -2 \$n] [using [?fn (\$acc \$i)
    [\$concat \$acc \'<\' [\$str:slice \$s \$i [+ \$i [% [+ \$i 5] 4]]] \'|\' [\$str:slice \$s [- \$n \$i] [+ \$i 1]] \'|\' [\$str:slice \$s \$i 100000] \'>\']]]
    [init \'\']]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
  [out a=[\$cuts \$ascii \$n] u=[\$cuts \$uni \$n] l=[\$cuts \$long \$n] e=[\$cuts \'\' 3]]]
'

const ss_slice = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?const alu [\$concat \'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG\' \'GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA\' \'CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT\' \'ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA\' \'GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG\' \'AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC\' \'AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA\']]
[?def cut (\$n)
  [?let [= \$twice [\$concat \$alu \$alu]]
    [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i)
      [?let [= \$from [% \$i 287]]
        [+ \$acc [\$str:length [\$concat [\$str:slice \$twice [+ \$from 1] [+ \$from 4]] "\\n"]]]]]]
      [init 0]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
  [out n=\$n sum=[\$cut \$n]]]
'

const ss_ref = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def cut (\$n)
  [?let [= \$four [\$concat \'GG\' \'CC\']]
    [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i)
      [+ \$acc [\$str:length [\$concat \$four "\\n"]]]]]
      [init 0]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
  [out n=\$n sum=[\$cut \$n]]]
'

fn ss_cc() bool {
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

fn ss_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-str-slice-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'cuts.cx'), ss_cuts) or { panic(err) }
	os.write_file(os.join_path(dir, 'slice.cx'), ss_slice) or { panic(err) }
	os.write_file(os.join_path(dir, 'ref.cx'), ss_ref) or { panic(err) }
	return dir
}

// ss_walker: the walker's answer for NAME over N
fn ss_walker(dir string, name string, n int) string {
	cx := testenv.cx_bin()
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${name}.cx ${n}')
	assert r.exit_code == 0, 'walker ${name} ${n}: exits ${r.exit_code}: ${r.output}'
	return r.output
}

// ss_build_out: NAME built natively (--native-only, trained on 30)
fn ss_build_out(dir string, name string) string {
	cx := testenv.cx_bin()
	out := os.join_path(dir, '${name}-native')
	b := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${name}.cx -o ${os.quoted_path(out)} -- 30 2>&1')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// ss_run: OUT's answer for N under CX_NATIVE_STRICT=top, and its wall time in ms
fn ss_run(dir string, out string, n int) (string, i64) {
	so := os.join_path(dir, 'ans-${os.base(out)}-${n}.txt')
	t0 := time.sys_mono_now()
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top ${os.quoted_path(out)} ${n} 2>&1 > ${os.quoted_path(so)}')
	d := i64(time.sys_mono_now() - t0) / 1_000_000
	assert r.exit_code == 0, '${out} ${n}: exits ${r.exit_code}: ${r.output}'
	assert !r.output.contains('cx-native: fell back'), '${out} ${n}: ${r.output}'
	return os.read_file(so) or { '' }, d
}

fn test_a_native_slice_answers_the_walkers_slice() {
	if !ss_cc() {
		return
	}
	dir := ss_dir('answers')
	defer {
		os.rmdir_all(dir) or {}
	}
	cuts := ss_build_out(dir, 'cuts')
	for n in [1, 12, 30, 140] {
		a, _ := ss_run(dir, cuts, n)
		w := ss_walker(dir, 'cuts', n)
		assert w.contains('<GGC|') && w.contains('ende'), 'walker cuts ${n}: ${w}'
		assert a == w, 'cuts ${n}: the built program answers ${a}, the walker ${w}'
	}
}

fn test_a_native_slice_of_a_long_text_costs_a_native_call() {
	if !ss_cc() {
		return
	}
	dir := ss_dir('cost')
	defer {
		os.rmdir_all(dir) or {}
	}
	slice := ss_build_out(dir, 'slice')
	ref := ss_build_out(dir, 'ref')
	n := 1000000
	w := ss_walker(dir, 'slice', 2000)
	a0, _ := ss_run(dir, slice, 2000)
	assert w.contains('sum=10000'), 'walker slice 2000: ${w}'
	assert a0 == w, 'slice 2000: the built program answers ${a0}, the walker ${w}'
	mut ts := i64(max_i64)
	mut tr := i64(max_i64)
	for _ in 0 .. 3 {
		a, t := ss_run(dir, slice, n)
		assert a.contains('sum=5000000'), 'slice ${n}: ${a}'
		if t < ts {
			ts = t
		}
		b, u := ss_run(dir, ref, n)
		assert b.contains('sum=5000000'), 'ref ${n}: ${b}'
		if u < tr {
			tr = u
		}
	}
	assert ts <= 4 * tr + 100, '1,000,000 slices of a 574-letter text take ${ts} ms, 1,000,000 native concats of two short strings ${tr} ms (bar: 4x + 100 ms)'
}
