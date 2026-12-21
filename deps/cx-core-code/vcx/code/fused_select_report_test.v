module code

import os

// fused_select_report_test.v — cx-core-code#272 (cx pivots, the plan record cx.md §cx:plan-report
// specifies): a selection the fused pass answers reports each clause as written — a binding it
// reads where it is named (sb_inline) as its kernel (:field, :lookup), its [order-by] :sort, its
// [limit] :limit, its yield :columns. The pass reported the clauses of the comprehension it ran (the
// bindings removed) against the clauses written, and the yield at the position after the [where]s:
// TPC-H q02's answer read [clause at=4 kind=:binding name='s' ran=:kernel kernel=:sort] and its
// yield ran=:walker; q18's ordered and limited answer read its yield ran=:walker.

fn fsr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,v,g'
	mut x := u64(272002)
	for _ in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 5000},${r[1] % 100000},${r[2] % 9 + 1}'
	}
	return sb.join('\n') + '\n'
}

fn fsr_runs(prog string) (string, PlanRun) {
	g_fused_force_off = false
	out := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return out, g_plan_runs.last()
}

fn test_a_fused_selection_reports_each_clause_as_written() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-report-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fsr_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$os [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], v: [cast \$r.v :int], g: [cast \$r.g :int]}]]]\n      [= \$m {1: 'a', 2: 'b', 3: 'c', 4: 'd', 5: 'e', 6: 'f', 7: 'g', 8: 'h', 9: 'i'}]\n"
	// a field binding and a lookup binding read where named, ordered and cut
	q1 := '[?to-array [?for [in \$o \$os] [where [> \$o.k 10]] [= \$x \$o.v] [= \$n [\$map:get \$m \$o.g]] [order-by \$x desc \$n] [limit 5] [yield {k: \$o.k, x: \$x, n: \$n}]]]'
	out1, pr1 := fsr_runs(head + '  ' + q1 + ']')
	assert !out1.starts_with('ERR '), out1
	assert pr1.fused, 'the selection walked'
	got1 := pr1.clauses.map('${it.kind}:${it.ran}:${it.kernel}')
	assert got1 == ['generator:kernel:scan', 'where:kernel:filter', 'binding:kernel:field',
		'binding:kernel:lookup', 'order-by:kernel:sort', 'limit:kernel:limit', 'yield:kernel:columns'], '${got1}'
	// no binding: an [order-by] and a [limit] (q18's answer), the yield the record
	q2 := '[?to-array [?for [in \$o \$os] [where [< \$o.v 50000]] [order-by \$o.v desc \$o.k] [limit 7] [yield \$o]]]'
	out2, pr2 := fsr_runs(head + '  ' + q2 + ']')
	assert !out2.starts_with('ERR '), out2
	got2 := pr2.clauses.map('${it.kind}:${it.ran}:${it.kernel}')
	assert got2 == ['generator:kernel:scan', 'where:kernel:filter', 'order-by:kernel:sort',
		'limit:kernel:limit', 'yield:kernel:columns'], '${got2}'
}
