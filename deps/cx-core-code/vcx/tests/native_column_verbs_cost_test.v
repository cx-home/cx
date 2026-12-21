module main

import os
import testenv

// native_column_verbs_cost_test.v — https://github.com/cx-home/cx-core-code/issues/307.
// The pivots programs (cx-core-code#165-#168: pivot, rank, rolling over a csv load)
// built with `cx build --native` ran 100x slower and 1000x heavier than the
// interpreter on the same program (box-p, 1e7 rows: p1 pivot 45.6 s / 24.7 GB native
// vs 0.33 s interpreted). The column verbs are the same runtime code in both tiers;
// the native binary reached them on a path the interpreter does not take:
//
//   - a load whose reader is written in place, [in $r [$csv:rows [$io:open …]]],
//     was not handed to the columnar engine (the source's io:open / env:argv read as
//     effect calls of the loop): native code walked the rows one at a time and built
//     a boxed record per row, so the verb got a plain list, not the shaped record
//     list its column kernel reads, and took the boxed path (a canonical key text
//     per row);
//   - the verb's answer (a shaped record list) was tested for absence at the host
//     site through Node.element(), which builds the list's flat twin: one map per
//     answer row, made on every call.
//
// The bound, per verb: built --native, the verb's own milliseconds (the program's
// first line under NCV_MS=1, best of 3) are at most 1.5x the interpreter's
// (CX_NATIVE=0) plus 3 ms, the whole process's peak resident set at most 1.25x the
// interpreter's plus 16 MB, and the answers equal.

const ncv_rows = 200000

fn ncv_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// t.csv: the pivots kit's T (gen.sql): g a partition of 1,000, k one of 100 pivot
// columns, ts one second apart ascending, v a float
fn ncv_files(dir string, n int) {
	mut t := ['g,k,ts,v']
	for i in 0 .. n {
		g := 1 + (i * 7919) % 1000
		k := 1 + (i * 31) % 100
		s := i % 60
		m := (i / 60) % 60
		h := (i / 3600) % 24
		d := 1 + i / 86400
		ts := '2024-01-${d:02}T${h:02}:${m:02}:${s:02}Z'
		v := f64((i * 104729) % 100000) / 1000.0
		t << '${g},c${k:03},${ts},${v}'
	}
	os.write_file(os.join_path(dir, 't.csv'), t.join('\n') + '\n') or { panic(err) }
}

// the pivots kit's program (STREAMS-box-p/kits/rc-data/07/p1.cx, 09/w1.cx, 09/w2.cx):
// the load with its reader written in place, then VERB once, timed
fn ncv_prog(verb string) string {
	return "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?lib 'cx-stdlib/table' as=table]
[?let [= \$x [?for [in \$r [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
               [yield {g: [cast \$r.g :int], k: \$r.k, ts: [\$time:parse-datetime \$r.ts], v: [cast \$r.v :float]}]]]
      [= \$n [\$count \$x]]
      [= \$t0 [\$time:monotonic-now]]
      [= \$c1 [\$count ${verb}]]
      [= \$t1 [\$time:monotonic-now]]
  [?do [?if [= [\$env:var-or-default \"NCV_MS\" \"0\"] \"1\"] [then [\$env:write-line [\$string [/ [- \$t1 \$t0] 1000000.0e0]]]] [else null]]
       [\$env:write-line [?str \"rows={\$c1} loaded={\$n}\"]]
       [\$env:exit 0]]]
"
}

// ncv_best: the least first line (the verb's ms) of 3 runs of CMD under NCV_MS=1
fn ncv_best(cmd string) f64 {
	mut best := f64(1.0e9)
	for _ in 0 .. 3 {
		r := os.execute("perl -e 'alarm 300; exec @ARGV' env NCV_MS=1 ${cmd}")
		assert r.exit_code == 0, '${cmd}: ${r.output}'
		ms := r.output.split_into_lines()[0].f64()
		if ms < best {
			best = ms
		}
	}
	return best
}

// ncv_peak_kb: the whole process's peak resident set of CMD, in KB (0: no timer)
fn ncv_peak_kb(cmd string) i64 {
	timer := '/usr/bin/time'
	if !os.exists(timer) {
		return 0
	}
	flag := $if macos { '-l' } $else { '-v' }
	t := os.execute("perl -e 'alarm 300; exec @ARGV' ${timer} ${flag} ${cmd} 2>&1 > /dev/null")
	assert t.exit_code == 0, '${cmd}: ${t.output}'
	for line in t.output.split_into_lines() {
		l := line.trim_space()
		if l.contains('maximum resident set size') || l.contains('Maximum resident set size') {
			num := l.split(' ').filter(it.len > 0 && it[0].is_digit())
			if num.len > 0 {
				v := num[0].replace(':', '').i64()
				return $if macos { v / 1024 } $else { v }
			}
		}
	}
	return 0
}

fn ncv_check(name string, verb string) {
	dir := os.join_path(os.temp_dir(), 'cx-ncv-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ncv_files(dir, ncv_rows)
	cx := testenv.cx_bin()
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, ncv_prog(verb)) or { panic(err) }
	qa := os.quoted_path(os.join_path(dir, 't.csv'))
	icmd := 'env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${qa}'
	walk := os.execute(icmd)
	assert walk.exit_code == 0, '${name} CX_NATIVE=0: ${walk.output}'
	assert walk.output.contains(' loaded=${ncv_rows}'), '${name} CX_NATIVE=0: ${walk.output}'
	if !ncv_kit() {
		return
	}
	out := os.join_path(dir, name)
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${qa}")
	assert b.exit_code == 0, '${name} --native build: ${b.output}'
	ncmd := 'env HOME=${os.quoted_path(dir)} ${os.quoted_path(out)} ${qa}'
	run := os.execute(ncmd)
	assert run.exit_code == 0 && run.output == walk.output, '${name} native ${run.output} vs ${walk.output}'
	nat := ncv_best(ncmd)
	itp := ncv_best(icmd)
	assert nat <= 1.5 * itp + 3.0, '${name}: the verb native ${nat} ms > 1.5 x the interpreter ${itp} ms + 3'
	npk := ncv_peak_kb(ncmd)
	ipk := ncv_peak_kb(icmd)
	if npk == 0 || ipk == 0 {
		println('skip: no peak resident set read for ${name}')
		return
	}
	assert npk <= ipk + ipk / 4 + 16 * 1024, '${name}: native peaked at ${npk} KB resident > 1.25 x the interpreter ${ipk} KB + 16 MB'
}

fn test_pivot_over_a_load_with_its_reader_in_place_is_not_slower_or_heavier_native() {
	ncv_check('pivot', '[\$table:pivot \$x {index: "g", columns: "k", values: "v", agg: :sum}]')
}

fn test_rank_over_a_load_with_its_reader_in_place_is_not_slower_or_heavier_native() {
	ncv_check('rank', '[\$table:rank \$x {order: "v", method: :min, as: "r", partition: "g"}]')
}

fn test_rolling_over_a_load_with_its_reader_in_place_is_not_slower_or_heavier_native() {
	ncv_check('rolling', '[\$table:rolling \$x "v" {size: 10, agg: :mean, as: "m", partition: "g"}]')
}
