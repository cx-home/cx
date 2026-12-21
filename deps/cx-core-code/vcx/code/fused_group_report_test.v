module code

import os

// fused_group_report_test.v — cx-core-code#283 (cx pivots, cx.md §cx:plan-report): a grouping the
// grouped pass runs after inlining a lookup binding (sb_inline_grouped, TPC-H q16's
// [= $p [$map:get $parts $x.ps_partkey]] [group-by ($p.p_brand, …)]) reports each clause as written.
//
// Before the fix the pass ran a copy of the comprehension without the inlined binding and wrote that
// copy's clause positions into the record of the comprehension as written: q16 reported
// `binding 'p' kernel=:field`, `binding 's' kernel=:hash-group` and its [group-by] as a row kernel.

fn fgr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'pk,sk,q'
	mut x := u64(272283)
	for _ in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 40 + 1},${r[1] % 900},${r[2] % 50}'
	}
	return sb.join('\n') + '\n'
}

fn test_a_grouping_with_an_inlined_lookup_binding_reports_each_clause_as_written() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-report-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'ps.csv')
	os.write_file(p, fgr_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	g_fused_force_off = false
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$ps [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int]}]]]\n      [= \$parts {1: {b: 'x', z: 1}, 2: {b: 'y', z: 2}, 3: {b: 'x', z: 3}, 4: {b: 'z', z: 1}, 5: {b: 'y', z: 1}, 6: {b: 'x', z: 2}, 7: {b: 'z', z: 3}, 8: {b: 'x', z: 1}, 9: {b: 'y', z: 3}, 10: {b: 'z', z: 2}}]\n"
	q := '[?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$parts \$x.pk]]] [= \$p [\$map:get \$parts \$x.pk]] [= \$s \$x.sk] [group-by (\$p.b, \$p.z)] [yield {b: [\$nth \$key 1], z: [\$nth \$key 2], n: [\$count [\$distinct \$group/s]]}]]]'
	out := eval_code('', head + '  ' + q + ']', 'cx') or { 'ERR ${err.msg()}' }
	assert !out.starts_with('ERR '), out
	pr := g_plan_runs.last()
	assert pr.fused, 'the grouping walked'
	got := pr.clauses.map('${it.kind}:${it.ran}:${it.kernel}')
	assert got.len == 6, '${got}'
	assert got[0] == 'generator:kernel:scan', '${got}'
	assert got[1] == 'where:kernel:lookup', '${got}'
	assert got[2] == 'binding:kernel:lookup', '${got}'
	assert got[3] == 'binding:kernel:field', '${got}'
	assert got[4] == 'group-by:kernel:hash-group', '${got}'
}
