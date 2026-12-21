module main

import os
import testenv

// native_top_pivots_test.v — cx-private#1934 (the 11-15 census's item C: the
// program's top level as a native entry): a program whose top-level form IS
// the workload — a [?let] over [$csv:rows [$io:open …]], a comprehension that
// shapes the rows as records, a comprehension with [group-by] / [order-by]
// whose yield reads the group's columns ($group/NAME), and a [?do] that
// prints — in the shape of the cx pivots kernels TPC-H q01 and H2O g1q8
// (bench/pivots/tpch/q01.cx, bench/pivots/h2o/g1q8.cx in cx-private): the
// walker, the compiled tree (the $group/NAME column read compiles,
// compiled_group_column_test) and the executable `cx build --native` writes
// answer alike. The OPEN half (cx-core-code#270 / #273, census items E and
// K): `--native --native-only` is refused at the top-level form until the
// comprehension over the rows an effect answered and the [group-by] /
// [order-by] comprehension are native; then the strict check applies.

fn ntp_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

struct NtpRun {
	code int
	out  string
}

fn ntp_run(cmd string) NtpRun {
	r := os.execute("perl -e 'alarm 900; exec @ARGV' ${cmd}")
	return NtpRun{
		code: r.exit_code
		out:  r.output.trim_space()
	}
}

const ntp_head = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/strings' as=str]
"

// q01's shape: the lines shipped by a date, by return flag and line status,
// with their sums, means and count, in key order; a row a line
const ntp_q01 = '[?let [= \$dir [\$nth [\$env:argv] 2]]
      [= \$lr [\$csv:rows [\$io:open [?str "{\$dir}/lineitem.csv"] "r"]]]
      [= \$li [?for [in \$r \$lr]
               [yield {l_returnflag: \$r.l_returnflag, l_linestatus: \$r.l_linestatus, l_shipdate: \$r.l_shipdate,
                       l_quantity: [cast \$r.l_quantity :float], l_extendedprice: [cast \$r.l_extendedprice :float],
                       l_discount: [cast \$r.l_discount :float], l_tax: [cast \$r.l_tax :float]}]]]
      [= \$ans [?to-array [?for [in \$l \$li]
                [where [<= \$l.l_shipdate "1998-09-02"]]
                [= \$qty \$l.l_quantity] [= \$price \$l.l_extendedprice] [= \$disc \$l.l_discount]
                [= \$dp [* \$l.l_extendedprice [- 1 \$l.l_discount]]]
                [= \$ch [* [* \$l.l_extendedprice [- 1 \$l.l_discount]] [+ 1 \$l.l_tax]]]
                [group-by (\$l.l_returnflag, \$l.l_linestatus)]
                [order-by \$key]
                [yield {l_returnflag: [\$nth \$key 1], l_linestatus: [\$nth \$key 2],
                        sum_qty: [\$sum \$group/qty], sum_base_price: [\$sum \$group/price],
                        sum_disc_price: [\$sum \$group/dp], sum_charge: [\$sum \$group/ch],
                        avg_qty: [/ [\$sum \$group/qty] \$count],
                        avg_price: [/ [\$sum \$group/price] \$count],
                        avg_disc: [/ [\$sum \$group/disc] \$count],
                        count_order: \$count}]]]]
  [?do [\$env:write-line [?str "{[\$count \$ans]} rows"]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [\$str:join [?to-array [?for [in \$v [\$map:values \$a]] [yield [\$string \$v]]]] "|"]]]]]
       [\$env:exit 0]]]
'

// g1q8's shape: the largest two v3 by id6
const ntp_g1q8 = '[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] "r"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id6: [cast \$r.id6 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$ans [?to-array [?for [in \$g [?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]]] [in \$v \$g.top] [yield {id6: \$g.id6, largest_v3: \$v}]]]]
  [?do [\$env:write-line [?str "{[\$count \$ans]} rows"]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [?str "{\$a.id6}|{\$a.largest_v3}"]]]]]
       [\$env:exit 0]]]
'

fn ntp_lineitem(dir string) {
	mut s := 'l_returnflag,l_linestatus,l_shipdate,l_quantity,l_extendedprice,l_discount,l_tax\n'
	flags := ['N', 'R', 'A']
	stats := ['O', 'F']
	for i in 0 .. 120 {
		d := if i % 7 == 0 { '1998-11-0${1 + i % 9}' } else { '1998-0${1 + i % 9}-1${i % 10}' }
		s += '${flags[i % 3]},${stats[(i / 3) % 2]},${d},${1 + i % 50},${1000 + i * 37}.${i % 100},0.0${i % 10},0.0${(i * 3) % 9}\n'
	}
	os.write_file(os.join_path(dir, 'lineitem.csv'), s) or { panic(err) }
}

fn ntp_g1(dir string) string {
	mut s := 'id1,id6,v3\n'
	for i in 0 .. 200 {
		s += 'id${1 + i % 5},${1 + i % 13},${(i * 7919) % 1000}.${i % 100}\n'
	}
	p := os.join_path(dir, 'g1.csv')
	os.write_file(p, s) or { panic(err) }
	return p
}

// ntp_check: PROG over ARG answers on the walker and on the compiled tree;
// built plain --native the executable answers the same. OPEN (the acceptance
// of https://github.com/cx-home/cx-core-code/issues/270 and
// https://github.com/cx-home/cx-core-code/issues/273, census items E and K):
// built --native --native-only it is refused at the top-level form — the
// comprehension over the rows the effect answered (an opaque source) and the
// [group-by] / [order-by] comprehension are outside the native subset, so the
// form runs on the walker. When the kernels are native this flips: the build
// is not refused and the executable answers WANT under CX_NATIVE_STRICT=top
// with no fallback (ntp_strict).
fn ntp_check(name string, body string, arg string, dir string) {
	cx := testenv.cx_bin()
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, ntp_head + body) or { panic(err) }
	q := os.quoted_path(cx)
	qp := os.quoted_path(prog)
	qa := os.quoted_path(arg)
	walker := ntp_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${qp} ${qa}')
	assert walker.code == 0, '${name} walker: exit ${walker.code} ${walker.out}'
	assert walker.out.contains(' rows'), '${name} walker: ${walker.out}'
	interp := ntp_run('env CX_NATIVE=0 ${q} --allow-all ${qp} ${qa}')
	assert interp.code == 0 && interp.out == walker.out, '${name} CX_NATIVE=0: exit ${interp.code} ${interp.out} vs walker ${walker.out}'
	if !ntp_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	plain := os.join_path(dir, '${name}-n')
	b :=
		ntp_run('${hd} ${q} build --native --allow-all ${qp} -o ${os.quoted_path(plain)} -- ${qa} 2>&1')
	assert b.code == 0, '${name} --native build: ${b.out}'
	run := ntp_run('${hd} ${os.quoted_path(plain)} ${qa}')
	assert run.code == 0 && run.out == walker.out, '${name} built --native: exit ${run.code} ${run.out} vs walker ${walker.out}'
	exe := os.join_path(dir, '${name}-s')
	bs :=
		ntp_run('${hd} ${q} build --native --native-only --allow-all ${qp} -o ${os.quoted_path(exe)} -- ${qa} 2>&1')
	if bs.code == 0 {
		ntp_strict(name, exe, qa, dir, walker.out)
		return
	}
	// the open case: refused at the program's top-level form, the walker's turn
	assert bs.code == 3 && bs.out.contains('fell back at a top-level form'), '${name} --native-only (open case, the kernels): exit ${bs.code} ${bs.out}'
}

// ntp_strict: the executable built --native-only answers WANT under
// CX_NATIVE_STRICT=top with no fallback
fn ntp_strict(name string, exe string, qa string, dir string, want string) {
	hd := 'env HOME=${os.quoted_path(dir)}'
	errf := os.join_path(dir, '${name}.strict.err')
	rs :=
		ntp_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(exe)} ${qa} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == want, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${want}'
}

fn test_a_q01_shaped_top_level_builds_native_and_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-ntp-q01-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ntp_lineitem(dir)
	ntp_check('q01s', ntp_q01, dir, dir)
}

fn test_a_g1q8_shaped_top_level_builds_native_and_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-ntp-g1q8-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	g1 := ntp_g1(dir)
	ntp_check('g1q8s', ntp_g1q8, g1, dir)
}
