module main

import os
import time
import testenv

// native_kdiv_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000 steps its random
// stream with `[% [+ [* $seed 3877] 29573] $im]`, $im the module's `[?const im 139968]`). A free name reaches
// native code as a value of the call, so the modulus was a 64-bit division by a variable for each of the
// 200,000,000 letters — on the seed's own dependency chain — where Go, with the literal, multiplies and shifts.
// Now a division or modulus of two ints whose divisor is a free int name that held K > 1 when the unit was
// generated divides by the literal K behind a test of the variable (`/* cxn kdiv */` is its mark), and by the
// variable for any other value.
//
// The other value's arm reads the divisor through a volatile: written as one expression, `(v == K) ? a % K : a % v`,
// the C compiler joins the arms into the division by the variable again (300,000,000 steps of the stream on box-2:
// 1.36 s specialised that way, 1.35 s plain, 1.17 s with the arms kept apart).
//
// The bars: the generated unit carries the specialised form for the const 139968 (modulus and division) and
// none for a const of 1 or a negative const; the answers equal CX_NATIVE=0's — negative dividends included
// (C's truncation both ways), a divisor of 1, a negative divisor; and 300,000,000 steps of the stream take at
// most 95 % of the time they take under CX_NATIVE_KDIV=0.

const kdiv_program = '[?const im 139968]
[?const one 1]
[?const neg -7]
[?def stream (\$n \$seed)
  [?reduce [\$range 1 \$n] [using [?fn (\$s \$i) [% [+ [* \$s 3877] 29573] \$im]]] [init \$seed]]]
[?def parts (\$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i)
    [?let [= \$x [- [* \$i 1000003] 70000000]]
      [+ \$acc [% \$x \$im] [\$idiv \$x \$im] [% \$x \$one] [\$idiv \$x \$one] [% \$x \$neg] [\$idiv \$x \$neg]]]]]
    [init 0]]]
{s: [\$stream 1000 42], s0: [\$stream 0 42], p: [\$parts 200], q: [\$parts 1]}'

fn test_a_modulus_by_a_noted_free_const_divides_by_the_literal() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nkd_${os.getpid()}')
	emit := os.join_path(dir, 'emit')
	os.mkdir_all(emit) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := kdiv_program
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains('s0: 42'), off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	cs := os.ls(emit) or { []string{} }
	mut nmod := 0
	mut ndiv := 0
	for f in cs {
		if !f.ends_with('.c') {
			continue
		}
		c := os.read_file(os.join_path(emit, f)) or { '' }
		nmod += c.count(') % 139968LL; else { volatile int64_t')
		ndiv += c.count(') / 139968LL; else { volatile int64_t')
		assert !c.contains(' 1LL; else { volatile'), '${f}: a divisor of 1 is specialised'
		assert !c.contains(' -7LL; else { volatile'), '${f}: a negative divisor is specialised'
		// one statement with two arms the C compiler joins again: `(v == K) ? a % K : a % v`
		// is `a % v` to it, the division this form is there to leave out
		assert !c.contains('LL) ? (('), '${f}: the two divisions are one expression'
	}
	assert nmod >= 2, 'the modulus by \$im divides by the literal in stream and in parts: ${nmod} sites in ${cs}'
	assert ndiv >= 1, 'the division by \$im divides by the literal in parts: ${ndiv} sites in ${cs}'
	// CX_NATIVE_KDIV=0: the plain division, the same answers
	emit0 := os.join_path(dir, 'emit0')
	os.mkdir_all(emit0) or { panic(err) }
	plain :=
		os.execute('HOME=${os.quoted_path(os.join_path(dir, 'h0'))} CX_NATIVE_KDIV=0 CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit0)} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert plain.exit_code == 0, plain.output
	assert plain.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), plain.output
	for f in os.ls(emit0) or { []string{} } {
		c := os.read_file(os.join_path(emit0, f)) or { '' }
		assert !c.contains('cxn kdiv'), '${f}: specialised under CX_NATIVE_KDIV=0'
	}
}

const kdiv_cost_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?const im 139968]
[?def stream (\$n \$seed)
  [?reduce [\$range 1 \$n] [using [?fn (\$s \$i) [% [+ [* \$s 3877] 29573] \$im]]] [init \$seed]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [= \$r [\$stream \$n 42]]
  [out seed=\$r]]
'

const kdiv_steps = 300000000

// kdiv_out: the cost program built natively under ENV (CX_NATIVE_KDIV is read when a unit is generated)
fn kdiv_out(cx string, dir string, name string, env string) string {
	home := os.join_path(dir, 'h-' + name)
	os.mkdir_all(home) or { panic(err) }
	src := os.join_path(dir, 'k.cx')
	out := os.join_path(dir, name)
	b := os.execute('env HOME=${os.quoted_path(home)} ${env} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(src)} -o ${os.quoted_path(out)} -- 1000 2>&1')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// kdiv_time: OUT's answer for N steps under ENV — the switch it was generated under: an OUT run under another
// finds its top-level form's unit under another key and leaves native code — and its fastest wall time of three in ms
fn kdiv_time(out string, env string, n int) (string, i64) {
	mut best := i64(max_i64)
	mut ans := ''
	for _ in 0 .. 3 {
		t0 := time.sys_mono_now()
		r := os.execute('env CX_NATIVE_STRICT=top ${env} ${os.quoted_path(out)} ${n}')
		d := i64(time.sys_mono_now() - t0) / 1_000_000
		assert r.exit_code == 0 && !r.output.contains('cx-native: fell back'), '${out} ${n}: exits ${r.exit_code}: ${r.output}'
		ans = r.output.trim_space()
		if d < best {
			best = d
		}
	}
	return ans, best
}

fn test_a_modulus_by_a_noted_free_const_costs_less_than_the_division() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	if !os.exists(os.join_path(os.dir(cx), 'native-kit', 'libcx-cli.a')) {
		println('skip: no link kit beside ${cx} (make build-vcx-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_nkc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'k.cx'), kdiv_cost_program) or { panic(err) }
	on := kdiv_out(cx, dir, 'k-on', 'CX_NATIVE_KDIV=1')
	off := kdiv_out(cx, dir, 'k-off', 'CX_NATIVE_KDIV=0')
	w := os.execute('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'k.cx'))} 1000')
	assert w.exit_code == 0, 'walker: ${w.output}'
	s1, _ := kdiv_time(on, 'CX_NATIVE_KDIV=1', 1000)
	s0, _ := kdiv_time(off, 'CX_NATIVE_KDIV=0', 1000)
	assert s1 == w.output.trim_space() && s0 == s1, '1000 steps: ${s1} specialised, ${s0} plain, the walker ${w.output}'
	mut ton := i64(max_i64)
	mut toff := i64(max_i64)
	mut aon := ''
	mut aoff := ''
	for _ in 0 .. 2 {
		a0, t0 := kdiv_time(off, 'CX_NATIVE_KDIV=0', kdiv_steps)
		aoff = a0
		if t0 < toff {
			toff = t0
		}
		a1, t1 := kdiv_time(on, 'CX_NATIVE_KDIV=1', kdiv_steps)
		aon = a1
		if t1 < ton {
			ton = t1
		}
	}
	assert aon == aoff && aon != '', 'the stream answers ${aon}, ${aoff} under CX_NATIVE_KDIV=0'
	assert ton * 100 <= toff * 95, '${kdiv_steps} steps take ${ton} ms, ${toff} ms built under CX_NATIVE_KDIV=0 (the bar: 95 %)'
}
