module main

import os
import testenv

// native_for_group_bind_test.v — cx-core-code#273 (cx-private#1934, the 11-15
// census's item K): a comprehension [?for [in $x S] (where|=)* [group-by K]
// ([order-by …])? [yield Y]] over a native collection compiles natively — the
// steps before the barrier per item, the groups by K (an int, a string or a
// sequence of either) in first-appearance order with their $key, $count and
// the columns `$group/NAME` of the binders the yield reads, the groups sorted
// by the order keys (stable, desc reversing), then Y per group — in the shape
// of the cx pivots kernels' group-by (TPC-H q01's [group-by ($l.l_returnflag,
// $l.l_linestatus)] [order-by $key] with [$sum $group/qty] / $count folds;
// H2O g1q8's [group-by $r.id6]). Before, the comprehension was refused ('for_
// with an [order-by] / [group-by]') and the def or the top-level form ran on
// the walker. walker == native (--native-only, strict).

fn ngb_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

struct NgbRun {
	code int
	out  string
}

fn ngb_run(cmd string) NgbRun {
	r := os.execute("perl -e 'alarm 600; exec @ARGV' ${cmd}")
	return NgbRun{
		code: r.exit_code
		out:  r.output.trim_space()
	}
}

const ngb_head = "[?lib 'cx-stdlib/env' as=env]
"

const ngb_rows = '[{f: "N", s: "O", q: 1.5e0, p: 10.0e0, k: 3}, {f: "R", s: "F", q: 2.0e0, p: 20.0e0, k: 1},
                   {f: "N", s: "O", q: 3.0e0, p: 30.0e0, k: 3}, {f: "A", s: "F", q: 4.0e0, p: 40.0e0, k: 2},
                   {f: "R", s: "F", q: 5.0e0, p: 50.0e0, k: 1}, {f: "N", s: "F", q: 6.0e0, p: 60.0e0, k: 2},
                   {f: "Z", s: "F", q: 7.0e0, p: 70.0e0, k: 3}]'

// q01's shape: a filter, binders, a sequence key, [order-by $key], the yield
// folding the binders' columns and reading $count and the key's members
const ngb_q01 = '[?let [= \$li ${ngb_rows}]
      [= \$ans [?to-array [?for [in \$l \$li]
                [where [<= \$l.f "R"]]
                [= \$qty \$l.q] [= \$dp [* \$l.q \$l.p]]
                [group-by (\$l.f, \$l.s)]
                [order-by \$key]
                [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sum_qty: [\$sum \$group/qty], sum_dp: [\$sum \$group/dp],
                        avg_qty: [/ [\$sum \$group/qty] \$count], n: \$count}]]]]
  [?do [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [?str "{\$a.f}|{\$a.s}|{\$a.sum_qty}|{\$a.sum_dp}|{\$a.avg_qty}|{\$a.n}"]]]]]
       [\$env:exit 0]]]
' // g1q8\'s shape: an int key, no order-by (first-appearance order), the yield
// reading $key, $count and a column
const ngb_g1 = '[?let [= \$d ${ngb_rows}]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v \$r.q] [group-by \$r.k] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]]]
  [?do [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [?str "{\$a.k}|{\$a.n}|{\$a.s}"]]]]]
       [\$env:exit 0]]]
' // a string key, [order-by $count desc $key], ties in first-appearance order
const ngb_desc = '[?let [= \$d ${ngb_rows}]
      [= \$ans [?to-array [?for [in \$r \$d] [group-by \$r.s] [order-by \$count desc \$key] [yield {s: \$key, n: \$count}]]]]
  [?do [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [?str "{\$a.s}|{\$a.n}"]]]]]
       [\$env:exit 0]]]
' // ngb_check: PROG answers on the walker, on the compiled tree and built
// --native --native-only alike; the executable runs under CX_NATIVE_STRICT=top
// with no fallback

fn ngb_check(name string, body string, dir string) {
	cx := testenv.cx_bin()
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, ngb_head + body) or { panic(err) }
	q := os.quoted_path(cx)
	qp := os.quoted_path(prog)
	walker := ngb_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert walker.code == 0, '${name} walker: exit ${walker.code} ${walker.out}'
	interp := ngb_run('env CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert interp.code == 0 && interp.out == walker.out, '${name} CX_NATIVE=0: exit ${interp.code} ${interp.out} vs walker ${walker.out}'
	if !ngb_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	exe := os.join_path(dir, '${name}-s')
	bs :=
		ngb_run('${hd} ${q} build --native --native-only --allow-all ${qp} -o ${os.quoted_path(exe)} 2>&1')
	assert bs.code == 0, '${name} --native-only build: exit ${bs.code} ${bs.out}'
	errf := os.join_path(dir, '${name}.strict.err')
	rs := ngb_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(exe)} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == walker.out, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${walker.out}'
}

fn test_a_group_by_with_binders_and_order_by_builds_native_and_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-ngb-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ngb_check('q01k', ngb_q01, dir)
	ngb_check('g1k', ngb_g1, dir)
	ngb_check('desc', ngb_desc, dir)
}
