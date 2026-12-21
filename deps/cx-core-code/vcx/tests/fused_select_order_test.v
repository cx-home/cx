module main

import os
import testenv

// fused_select_order_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted, CX_NATIVE=0): a
// selection whose [where]s are followed by an [order-by] of the records' fields and a [limit] of an
// int literal, its yield a record of fields and lookups,
//
//   [?to-array [?for [in $o $orders] [where [$present [$map:get $big $o.o_orderkey]]]
//                [order-by $o.o_totalprice desc $o.o_orderdate] [limit 100]
//                [yield {c_name: [$map:get $names $o.o_custkey], o_orderkey: $o.o_orderkey, …,
//                        sum_qty: [$map:get $big $o.o_orderkey]}]]]
//
// (TPC-H q18 as the colbars kit writes it; q15 the same with [order-by $s.s_suppkey] and a float
// lookup) runs on the columns — kept, sorted by the walker's comparator (ties in row order), cut,
// the lookups read per chunk — and answers what CX_FUSED=0 (the walker) answers. The plan record
// (--plans) names it: path=:fused, the order-by kernel=:sort, the limit kernel=:limit. Before the
// fix the comprehension ran on the walker (path=:walker; CX_STRICT_FALLBACK=1 refused q15 and q18
// at 38:26). An [order-by] of an expression stays the walker's, same answer.

const fso_rows = 30000

fn fso_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-order-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	mut b := []string{cap: fso_rows + 1}
	b << 'ok,ck,price,odate'
	mut x := u64(272018)
	for i in 0 .. fso_rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		b << '${i + 1},${r[0] % 500 + 1},${f64(r[1] % 2000) * 25.0:.2f},199${r[2] % 8}-0${r[2] % 9 + 1}-1${r[0] % 10}'
	}
	os.write_file(os.join_path(dir, 'orders.csv'), b.join('\n') + '\n') or { panic(err) }
	return dir
}

fn fso_run(dir string, env string, body string) os.Result {
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/json' as=json]
[?let [= \$r0 [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$orders [?for [in \$r \$r0] [yield {o_orderkey: [cast \$r.ok :int], o_custkey: [cast \$r.ck :int], o_totalprice: [cast \$r.price :float], o_orderdate: \$r.odate}]]]
      [= \$big [?for-map [in \$o \$orders] [where [> \$o.o_totalprice 30000.0e0]] [yield-map \$o.o_orderkey \$o.o_totalprice]]]
      [= \$names [?for-map [in \$o \$orders] [where [< \$o.o_orderkey 501]] [yield-map \$o.o_orderkey [?str \"Customer#{\$o.o_orderkey}\"]]]]
      [= \$ans ${body}]
  [?do [\$env:write-line [\$json:emit \$ans]] [\$env:exit 0]]]
") or { panic(err) }
	return os.execute('env CX_NATIVE=0 ${env} ${os.quoted_path(testenv.cx_bin())} --plans --allow-all ${os.quoted_path(prog)} ${os.quoted_path(os.join_path(dir, 'orders.csv'))} 2>&1')
}

// the answer line (the JSON), and the plan record of the comprehension at `line`
fn fso_split(r os.Result, line int) (string, string) {
	mut ans := ''
	mut plan := ''
	for l in r.output.split_into_lines() {
		if l.starts_with('[plan ') {
			if l.contains("kind=:order-by") || l.contains('kind=:limit') {
				plan = l
			}
		} else if l.starts_with('[') || l.starts_with('{') {
			ans = l
		}
	}
	_ = line
	return ans, plan
}

const fso_cases = {
	'q18':      '[?to-array [?for [in \$o \$orders] [where [\$present [\$map:get \$big \$o.o_orderkey]]] [order-by \$o.o_totalprice desc \$o.o_orderdate] [limit 100] [yield {c_name: [\$map:get \$names \$o.o_custkey], o_orderkey: \$o.o_orderkey, o_orderdate: \$o.o_orderdate, o_totalprice: \$o.o_totalprice, sum_qty: [\$map:get \$big \$o.o_orderkey]}]]]'
	'q15':      '[?to-array [?for [in \$o \$orders] [where [\$present [\$map:get \$big \$o.o_orderkey]]] [where [< \$o.o_totalprice 30100.0e0]] [order-by \$o.o_custkey] [yield {k: \$o.o_orderkey, total: [\$map:get \$big \$o.o_orderkey]}]]]'
	'ties':     '[?to-array [?for [in \$o \$orders] [where [< \$o.o_totalprice 500.0e0]] [order-by \$o.o_orderdate] [yield \$o]]]'
	'lim-past': '[?to-array [?for [in \$o \$orders] [where [< \$o.o_totalprice 300.0e0]] [order-by \$o.o_custkey desc \$o.o_totalprice] [limit 100000] [yield \$o.o_orderkey]]]'
	'lim-zero': '[?to-array [?for [in \$o \$orders] [where [< \$o.o_totalprice 300.0e0]] [order-by \$o.o_custkey] [limit 0] [yield \$o]]]'
}

fn test_an_ordered_limited_selection_runs_on_the_columns_as_the_walker_answers() {
	dir := fso_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	for name, body in fso_cases {
		w := fso_run(dir, 'CX_FUSED=0', body)
		f := fso_run(dir, '', body)
		assert w.exit_code == 0, '${name}: the walker: ${w.output}'
		assert f.exit_code == 0, '${name}: ${f.output}'
		wa, _ := fso_split(w, 0)
		fa, fp := fso_split(f, 0)
		assert wa.len >= 2, '${name}: no answer: ${w.output}'
		assert fa == wa, '${name}: the answers differ (kernel ${fa.len} B, walker ${wa.len} B)'
		assert fp.contains('path=:fused'), '${name}: the ordered selection walked: ${fp}'
		assert fp.contains('kind=:order-by ran=:kernel kernel=:sort'), '${name}: ${fp}'
	}
	// an [order-by] of an expression: the walker's, the same answer
	eb := '[?to-array [?for [in \$o \$orders] [where [< \$o.o_totalprice 300.0e0]] [order-by [- 0 \$o.o_custkey]] [yield \$o.o_orderkey]]]'
	ew, _ := fso_split(fso_run(dir, 'CX_FUSED=0', eb), 0)
	ef, _ := fso_split(fso_run(dir, '', eb), 0)
	assert ew == ef, 'an expression key: the answers differ'
}
