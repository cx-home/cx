module main

import os
import time
import testenv

// native_first_scan_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000 draws each of its
// 200,000,000 letters with `[$first [?for [in ($p, $letter) $rows] [where [> $p $r]] [take 1] [yield $letter]]]`,
// $rows the 15 or the 4 cumulative probabilities and $r a random draw). Native code ran the comprehension as a
// loop left at the first row whose `where` holds: a branch on a random value, which the processor cannot
// predict — one miss a letter, and the next letter's seed waits behind each (box-2, the letter loop's C per
// 100,000,000 letters: 1.49 s over the 15 rows and 1.23 s over the 4, where Go's loop shape takes 1.25 / 1.01).
// Now a first-match comprehension over a collection of at most 16 items whose item and `where` code is a
// straight line of pure assignments runs that code for every item first, from the last to the first, keeping
// the lowest index that matches with a conditional move (`/* cxn fscan */` is its mark), and the loop starts
// at that index: 0.83 s / 0.52 s.
//
// The bars: the generated units carry the pass for the draw, and none for a `where` that can refuse (an int
// modulus: a row past the first match may hold a zero the comprehension never reaches); the answers equal
// CX_NATIVE=0's — the first of several matching rows, a table out of order, the last row, no row, no rows at
// all, 16 and 17 rows, a single-name generator, the refusing `where`; CX_NATIVE_FSCAN=0 generates no pass and
// answers the same; and 40,000,000 draws take at most 80 % of the time they take built under CX_NATIVE_FSCAN=0.

const first_scan_program = '[?const rows ((0.3e0, \x27a\x27), (0.5e0, \x27c\x27), (0.8e0, \x27g\x27), (1.0e0, \x27t\x27))]
[?const mixed ((0.9e0, \x27x\x27), (0.1e0, \x27y\x27), (0.95e0, \x27z\x27), (0.9e0, \x27w\x27))]
[?const none-rows [?drop 4 \$rows]]
[?const ints ((3, \x27a\x27), (0, \x27b\x27), (4, \x27c\x27))]
[?const nums (5, 9, 2, 14, 9)]
[?def table (\$n) [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield ([/ [cast \$i :float] [cast \$n :float]], [\$concat \x27L\x27 [cast \$i :string]])]]]]
[?def draw (\$rows \$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i)
    [?let [= \$r [/ [cast [% [* \$i 7] 10] :float] 10.0e0]]
      [\$concat \$acc [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]]]]
    [init \x27\x27]]]
[?def pick (\$rows \$r) [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]
[?def over (\$xs \$k) [\$first [?for [in \$x \$xs] [where [> \$x \$k]] [take 1] [yield [* \$x 10]]]]]
[?def left (\$rows \$k) [\$first [?for [in (\$d, \$letter) \$rows] [where [> [% 10 \$d] \$k]] [take 1] [yield \$letter]]]]
{d: [\$draw \$rows 40], m: [\$draw \$mixed 40], e: [\$count [\$draw \$rows 0]],
 last: [\$pick \$rows 0.9e0], head: [\$pick \$rows 0.0e0], z: [\$count [\$pick \$rows 2.0e0]],
 x: [\$pick \$mixed 0.5e0], x2: [\$pick \$mixed 0.92e0], x3: [\$pick \$mixed 0.05e0],
 nr: [\$count [\$pick \$none-rows 0.1e0]],
 t16: [\$pick [\$table 16] 0.5e0], t16l: [\$pick [\$table 16] 0.97e0], t16z: [\$count [\$pick [\$table 16] 1.0e0]],
 t17: [\$pick [\$table 17] 0.5e0], t17l: [\$pick [\$table 17] 0.97e0], t17z: [\$count [\$pick [\$table 17] 1.0e0]],
 o: [\$over \$nums 8], o2: [\$over \$nums 13], oz: [\$count [\$over \$nums 14]],
 l: [\$left \$ints 0]}'

const first_scan_answer = 'd: gcatgatgcagcatgatgcagcatgatgcagcatgatgca, m: xxxxxxzxxxxxxxxxzxxxxxxxxxzxxxxxxxxxzxxx, e: 1, last: t, head: a, z: 0, x: x, x2: z, x3: x, nr: 0, t16: L9, t16l: L16, t16z: 0, t17: L9, t17l: L17, t17z: 0, o: 90, o2: 140, oz: 0, l: a'

fn first_scan_units(emit string) (int, int) {
	mut nscan := 0
	mut nfirst := 0
	for f in os.ls(emit) or { []string{} } {
		if !f.ends_with('.c') {
			continue
		}
		c := os.read_file(os.join_path(emit, f)) or { '' }
		nscan += c.count('/* cxn fscan */')
		nfirst += c.count('_done: ;')
	}
	return nscan, nfirst
}

fn test_a_first_match_over_a_short_collection_is_scanned_without_a_branch() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nfs_${os.getpid()}')
	emit := os.join_path(dir, 'emit')
	os.mkdir_all(emit) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := first_scan_program
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains(first_scan_answer), off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	nscan, nfirst := first_scan_units(emit)
	// draw, pick and over each carry the pass; left's `where` can refuse and carries none
	assert nscan == 3, 'draw, pick and over scan without a branch and left does not: ${nscan} passes in ${nfirst} comprehensions of ${os.ls(emit) or {
		[]string{}
	}}'
	for f in os.ls(emit) or { []string{} } {
		c := os.read_file(os.join_path(emit, f)) or { '' }
		for part in c.split('/* cxn fscan */')[1..] {
			pass := part.all_before('for (')
			assert !pass.contains('return') && !pass.contains('ctx') && !pass.contains('% '), '${f}: the pass holds code that can refuse or act: ${pass}'
			assert pass.contains(' ? ') && pass.contains('; } }'), '${f}: the pass keeps the index by a conditional move: ${pass}'
		}
	}
	// CX_NATIVE_FSCAN=0: the loop alone, the same answers
	emit0 := os.join_path(dir, 'emit0')
	os.mkdir_all(emit0) or { panic(err) }
	plain :=
		os.execute('HOME=${os.quoted_path(os.join_path(dir, 'h0'))} CX_NATIVE_FSCAN=0 CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit0)} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert plain.exit_code == 0, plain.output
	assert plain.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), plain.output
	n0, f0 := first_scan_units(emit0)
	assert n0 == 0 && f0 >= 4, 'no pass under CX_NATIVE_FSCAN=0: ${n0} in ${f0} comprehensions'
}

const first_scan_cost_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?const im 139968]
[?const rows ((0.3029549426680e0, \x27a\x27), (0.5009432431601e0, \x27c\x27), (0.6984905497992e0, \x27g\x27), (1.0e0, \x27t\x27))]
[?def draws (\$rows \$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$st \$i)
    [?let [= \$s [% [+ [* \$st.seed 3877] 29573] \$im]] [= \$r [/ [cast \$s :float] [cast \$im :float]]]
          [= \$l [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]
      {seed: \$s, sum: [+ \$st.sum [\$str:length \$l] [?if [= \$l \x27g\x27] [then 1] [else 0]]]}]]]
    [init {seed: 42, sum: 0}]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [= \$r [\$draws \$rows \$n]]
  [out seed=\$r.seed sum=\$r.sum]]
'

const first_scan_draws = 40000000

// first_scan_out: the cost program built natively under ENV (CX_NATIVE_FSCAN is read when a unit is generated)
fn first_scan_out(cx string, dir string, name string, env string) string {
	home := os.join_path(dir, 'h-' + name)
	os.mkdir_all(home) or { panic(err) }
	src := os.join_path(dir, 'f.cx')
	out := os.join_path(dir, name)
	b := os.execute('env HOME=${os.quoted_path(home)} ${env} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(src)} -o ${os.quoted_path(out)} -- 1000 2>&1')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// first_scan_time: OUT's answer for N draws under ENV — the switch it was generated under (an OUT run under
// another finds its top-level form's unit under another key and leaves native code) — and its fastest wall
// time of three in ms
fn first_scan_time(out string, env string, n int) (string, i64) {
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

fn test_a_first_match_scanned_without_a_branch_costs_less_than_the_loop() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	if !os.exists(os.join_path(os.dir(cx), 'native-kit', 'libcx-cli.a')) {
		println('skip: no link kit beside ${cx} (make build-vcx-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_nfc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'f.cx'), first_scan_cost_program) or { panic(err) }
	on := first_scan_out(cx, dir, 'f-on', 'CX_NATIVE_FSCAN=1')
	off := first_scan_out(cx, dir, 'f-off', 'CX_NATIVE_FSCAN=0')
	w := os.execute('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'f.cx'))} 1000')
	assert w.exit_code == 0, 'walker: ${w.output}'
	s1, _ := first_scan_time(on, 'CX_NATIVE_FSCAN=1', 1000)
	s0, _ := first_scan_time(off, 'CX_NATIVE_FSCAN=0', 1000)
	assert s1 == w.output.trim_space() && s0 == s1, '1000 draws: ${s1} scanned, ${s0} looped, the walker ${w.output}'
	mut ton := i64(max_i64)
	mut toff := i64(max_i64)
	mut aon := ''
	mut aoff := ''
	for _ in 0 .. 2 {
		a0, t0 := first_scan_time(off, 'CX_NATIVE_FSCAN=0', first_scan_draws)
		aoff = a0
		if t0 < toff {
			toff = t0
		}
		a1, t1 := first_scan_time(on, 'CX_NATIVE_FSCAN=1', first_scan_draws)
		aon = a1
		if t1 < ton {
			ton = t1
		}
	}
	assert aon == aoff && aon != '', 'the draws answer ${aon}, ${aoff} under CX_NATIVE_FSCAN=0'
	assert ton * 100 <= toff * 80, '${first_scan_draws} draws take ${ton} ms, ${toff} ms built under CX_NATIVE_FSCAN=0 (the bar: 80 %)'
}
