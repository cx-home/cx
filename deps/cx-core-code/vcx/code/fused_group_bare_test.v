module code

import os

// fused_group_bare_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a grouping with no
// clause between its generator and its [group-by],
//
//   [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key, true)]]]
//
// (TPC-H q22's buyers as the colbars kit writes it) runs in the grouped pass and answers the
// walker's bytes: the groups' keys in first-appearance order, their counts, a tuple or a map
// literal yield. Before the fix only a comprehension of three or more clauses reached the fused
// passes (eval_for_comp_fused_any), so this two-clause grouping walked every row (22 of q22's 34 ms
// at SF0.1; q22 507 ms at SF1 against pandas' 13).

fn fgb_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ck,st,pri'
	mut x := u64(272022)
	for _ in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 3001 + 1},${['F', 'O', 'P'][r[1] % 3]},${r[2] % 5 + 1}-PRI'
	}
	return sb.join('\n') + '\n'
}

fn fgb_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_grouping_with_no_clause_before_its_group_by_runs_fused_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-bare-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fgb_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$os [?for [in \$r \$r0] [yield {ck: [cast \$r.ck :int], st: \$r.st, pri: \$r.pri}]]]\n"
	cases := {
		// q22's buyers: a map of each key to true
		'q22-buyers': '[?to-map [?for [in \$o \$os] [group-by \$o.ck] [yield (\$key, true)]]]'
		// the key and its count, as a map literal (the aggregate kernels' shape)
		'count':      '[?to-array [?for [in \$o \$os] [group-by \$o.ck] [yield {k: \$key, n: \$count}]]]'
		// a text key, the count in a tuple, ordered
		'text-key':   '[?to-array [?for [in \$o \$os] [group-by \$o.pri] [order-by \$key] [yield (\$key, \$count)]]]'
		// a tuple key of an int and a text field
		'tuple-key':  '[?to-map [?for [in \$o \$os] [group-by (\$o.ck, \$o.st)] [yield (\$key, \$count)]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fgb_eval(prog, true)
			fused := fgb_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
			// the grouping is the last comprehension the program finishes: its plan record
			assert g_plan_runs.len > 0 && g_plan_runs.last().fused, '${name} on ${workers}: the grouping walked'
		}
	}
}
