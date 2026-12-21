module main

import os
import testenv

// native_fcomp_sum_test.v — https://github.com/cx-home/cx-private/issues/2047 (the
// native row: native not slower than the interpreter). The H2O join queries
// (j1q1–j1q5) sum a field of the join's answer two ways:
//
//   [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]]
//   [$sum [?to-array [?for [in $r $jn] [= $w [$map:get $r "v2"]] [where [!= $w null]] [yield $w]]]]
//
// The interpreter's [$sum] over a [?to-array] of such a comprehension is one
// fused fold over the field's column (fused_project.v: sum_column_comp); native
// code handed the [?to-array] alone to the columnar site and summed its answer
// at a 'sum' host site — an array of one item per joined row, built and walked:
// on core 0d14421f the box-p row read j1q1–j1q5 native 2.1–4.5x the
// interpreter's query ms, and at 1e6 rows j1q1 read 85 ms native vs 7 ms.
//
// The bound: built --native-only, the join-and-sum's own milliseconds (the
// program's first line under NFC_MS=1, best of 3) are at most 1.5x the
// interpreter's (CX_NATIVE=0) plus 2 ms, and the answers equal.

fn nfs_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// x.csv: N rows, id1 in 0..9 (every row joins one row of y.csv); y.csv: 10 rows
fn nfs_files(dir string, n int) {
	mut x := ['id1,v1']
	for i in 0 .. n {
		x << '${i % 10},${f64((i * 7) % 100) * 0.5}'
	}
	os.write_file(os.join_path(dir, 'x.csv'), x.join('\n') + '\n') or { panic(err) }
	mut y := ['id1,v2']
	for i in 0 .. 10 {
		y << '${i},${f64(i) * 1.5}'
	}
	os.write_file(os.join_path(dir, 'y.csv'), y.join('\n') + '\n') or { panic(err) }
}

// H2O j1q1's shape: two loads, their equi-join on an int key, a [$sum] of a
// field of the join's answer and of its present cells, and the count
const nfs_jsum = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?lib 'cx-stdlib/map' as=map]
[?let [= \$xr [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$x [?for [in \$r \$xr] [yield {id1: [cast \$r.id1 :int], v1: [cast \$r.v1 :float]}]]]
      [= \$sr [\$csv:rows [\$io:open [\$nth [\$env:argv] 3] \"r\"]]]
      [= \$y [?for [in \$r \$sr] [yield {id1: [cast \$r.id1 :int], v2: [cast \$r.v2 :float]}]]]
      [= \$t0 [\$time:monotonic-now]]
      [= \$ans [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.id1 \$b.id1]] [yield {id1: \$a.id1, v1: \$a.v1, v2: \$b.v2}]]]] ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r \"v2\"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]})]]
      [= \$t1 [\$time:monotonic-now]]
  [?do [?if [= [\$env:var-or-default \"NFC_MS\" \"0\"] \"1\"] [then [\$env:write-line [\$string [/ [- \$t1 \$t0] 1000000.0e0]]]] [else null]]
       [\$env:write-line [?str \"v1 {\$ans.v1} v2 {\$ans.v2} n {\$ans.n}\"]]
       [\$env:exit 0]]]
"

// nfs_best: the least first line (the query's ms) of 3 runs of CMD under NFC_MS=1
fn nfs_best(cmd string) f64 {
	mut best := f64(1.0e9)
	for _ in 0 .. 3 {
		r := os.execute("perl -e 'alarm 120; exec @ARGV' env NFC_MS=1 ${cmd}")
		assert r.exit_code == 0, '${cmd}: ${r.output}'
		ms := r.output.split_into_lines()[0].f64()
		if ms < best {
			best = ms
		}
	}
	return best
}

// nfs_row: the row at N rows of x.csv — the answers equal, the native join-and-sum
// at most 1.5x the interpreter's plus 2 ms
fn nfs_row(n int) {
	dir := os.join_path(os.temp_dir(), 'cx-nfs-${os.getpid()}-${n}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nfs_files(dir, n)
	cx := testenv.cx_bin()
	prog := os.join_path(dir, 'jsum.cx')
	os.write_file(prog, nfs_jsum) or { panic(err) }
	qa := ['x.csv', 'y.csv'].map(os.quoted_path(os.join_path(dir, it))).join(' ')
	walk := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${qa}')
	assert walk.exit_code == 0, 'jsum CX_NATIVE=0: ${walk.output}'
	assert walk.output.starts_with('v1 ') && walk.output.contains(' n ${n}'), 'jsum CX_NATIVE=0: ${walk.output}'
	if !nfs_kit() {
		return
	}
	out := os.join_path(dir, 'jsum')
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${qa}")
	assert !b.output.contains('fell back'), 'jsum fell back: ${b.output}'
	assert b.exit_code == 0, 'jsum --native-only build: ${b.output}'
	errf := os.join_path(dir, 'strict.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top ${os.quoted_path(out)} ${qa} 2>${os.quoted_path(errf)}")
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), 'jsum strict=top fell back: ${list}'
	assert run.exit_code == 0 && run.output == walk.output, 'jsum native ${run.output} vs ${walk.output} ${list}'
	nat := nfs_best('HOME=${os.quoted_path(dir)} ${os.quoted_path(out)} ${qa}')
	itp := nfs_best('CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${qa}')
	assert nat <= 1.5 * itp + 2.0, 'jsum at ${n} rows: native ${nat} ms > 1.5 x the interpreter ${itp} ms + 2'
}

fn test_a_sum_of_a_join_answers_field_is_not_slower_native() {
	nfs_row(200000)
}

// https://github.com/cx-home/cx-core-code/issues/364: the 2 ms allowance hid a
// native join that gathered its whole answer (the record's 'fcomp' site had no
// [?let] hint) at 200,000 rows on arm64; at 1,000,000 rows it read 6.12-6.51 ms
// native against the interpreter's 1.73-1.88 (design-core364a, 12-07)
fn test_a_sum_of_a_join_answers_field_at_a_million_rows_is_not_slower_native() {
	nfs_row(1000000)
}
