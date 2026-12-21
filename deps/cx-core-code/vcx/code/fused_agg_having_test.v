module code

import os

// fused_agg_having_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): two groupings the
// aggregate kernels (fused_agg.v) answer, each as the walker answers it.
//
// (1) a [where] after the [group-by] that compares the group's aggregates (TPC-H q18's large orders
// as the colbars kit writes it):
//
//   [?to-map [?for [in $l $li] [= $q $l.l_quantity] [group-by $l.l_orderkey]
//              [where [> [$sum $group/q] 300]] [yield ($key, [$sum $group/q])]]]
//
// Before the fix the aggregate kernels took only a yield (and one [order-by]) after the barrier, so
// this grouping ran its [where] and yield per group in the grouped pass's row kernels: 170 of q18's
// 172 ms at SF0.1 (q18 2.4 s at SF1 against pandas' 0.12 s).
//
// (2) a [where] before the [group-by] that compares two fields (TPC-H q21's late lines):
//
//   [?to-map [?for [in $l $li] [where [> $l.l_receiptdate $l.l_commitdate]] [= $s $l.l_suppkey]
//              [group-by $l.l_orderkey] [yield ($key, [$count [$distinct $group/s]])]]]
//
// Two fields are a comparison (fl_cmp_of), not a selection's predicate, and a comparison marked the
// plan as reading lookups, so the aggregate kernels never ran over the rows it keeps: 245 of q21's
// 310 ms at SF0.1 (q21 3.8 s at SF1 against pandas' 0.70 s).

fn fah_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,qty,sk,cd,rd,n'
	mut x := u64(272018)
	for _ in 0 .. rows {
		mut r := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		cd := '1995-0${r[3] % 9 + 1}-1${r[3] % 10}'
		rd := '1995-0${r[4] % 9 + 1}-1${r[4] % 10}'
		sb << '${r[0] % 3001 + 1},${r[1] % 50 + 1}.5,${r[2] % 40 + 1},${cd},${rd},${r[5] % 7}'
	}
	return sb.join('\n') + '\n'
}

fn fah_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fah_check(cases map[string]string) {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-having-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, fah_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], qty: [cast \$r.qty :float], sk: [cast \$r.sk :int], cd: \$r.cd, rd: \$r.rd, n: [cast \$r.n :int]}]]]\n"
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fah_eval(prog, true)
			before := g_fused_agg_runs
			fused := fah_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > before, '${name} on ${workers}: the aggregate kernels did not answer the grouping'
		}
	}
}

fn test_a_where_on_the_groups_aggregates_after_the_group_by_runs_in_the_aggregate_kernels() {
	fah_check({
		// q18's large orders: a float sum compared with an int literal, the sum in the yield
		'q18-big':    '[?to-map [?for [in \$l \$li] [= \$q \$l.qty] [group-by \$l.ok] [where [> [\$sum \$group/q] 300]] [yield (\$key, [\$sum \$group/q])]]]'
		// the count against a literal on the left, a map literal yield
		'count-left': '[?to-array [?for [in \$l \$li] [group-by \$l.ok] [where [< 11 \$count]] [yield {k: \$key, n: \$count}]]]'
		// two [where]s (an int sum, a float literal), then an [order-by] of the groups
		'two-ordered': '[?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$q \$l.qty] [group-by \$l.ok] [where [>= [\$sum \$group/s] 200]] [where [!= [\$max \$group/q] 50.5e0]] [order-by [\$sum \$group/s] desc \$key] [yield {k: \$key, s: [\$sum \$group/s], m: [\$max \$group/q]}]]]'
		// a [where] that keeps no group
		'none-kept':  '[?to-array [?for [in \$l \$li] [= \$q \$l.qty] [group-by \$l.n] [where [< [\$sum \$group/q] 0]] [yield (\$key, \$count)]]]'
		// equality of two aggregates of the group
		'two-aggs':   '[?to-array [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [where [= [\$max \$group/s] [\$min \$group/s]]] [yield (\$key, \$count)]]]'
	})
}

fn test_a_where_comparing_two_fields_before_the_group_by_runs_in_the_aggregate_kernels() {
	fah_check({
		// q21's late lines: the distinct suppliers of each order's late lines
		'q21-lates':  '[?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'
		// with a field-against-literal [where] too, and a map literal yield
		'with-pred':  '[?to-array [?for [in \$l \$li] [where [> \$l.n 2]] [where [<= \$l.cd \$l.rd]] [= \$q \$l.qty] [group-by \$l.sk] [yield {k: \$key, c: \$count, t: [\$sum \$group/q]}]]]'
		// two int fields compared, an int sum
		'int-fields': '[?to-array [?for [in \$l \$li] [where [< \$l.n \$l.sk]] [= \$s \$l.sk] [group-by \$l.n] [yield (\$key, \$count, [\$sum \$group/s])]]]'
	})
}

// (3) a [?to-map] whose source is a grouping the aggregate kernels answer with ($key, X) pairs of
// an int key (q21's $supps / $lates, q18's $big): the map is built from the groups — each entry
// from the key's int and the output, in group order — with no pair per group made and read back
// (g_fa_map_runs). q21's supps map at SF0.1: 30 ms, of which 6 ms is the grouping itself.
fn test_a_to_map_of_a_grouping_the_aggregate_kernels_answer_is_built_from_the_groups() {
	cases := {
		'q21-supps':  '[?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'
		'q18-big':    '[?to-map [?for [in \$l \$li] [= \$q \$l.qty] [group-by \$l.ok] [where [> [\$sum \$group/q] 300]] [yield (\$key, [\$sum \$group/q])]]]'
		'ordered':    '[?to-map [?for [in \$l \$li] [= \$q \$l.qty] [group-by \$l.n] [order-by [\$max \$group/q] desc] [yield (\$key, [\$max \$group/q])]]]'
		'count':      '[?to-map [?for [in \$l \$li] [group-by \$l.sk] [yield (\$key, \$count)]]]'
	}
	before := g_fa_map_runs
	fah_check(cases)
	assert g_fa_map_runs >= before + u64(2 * cases.len), 'the maps were not built from the groups: ${g_fa_map_runs - before} of ${2 * cases.len}'
}

// (4) a grouping whose pair yield holds a literal (TPC-H q04's late orders and q22's buyers:
// [yield ($key, true)]), and a grouping with [where]s before its barrier that reads no column but
// its key (q04's [where [< $l.l_commitdate $l.l_receiptdate]] [group-by $l.l_orderkey]): the
// aggregate kernels answer both — the literal is the walker's value in every group's pair, and the
// kept rows' key gathered alone is a list of one column. Before the fix a literal item left the
// grouping to the grouped pass, and the gather of one column refused (a record shape holds two or
// more keys), so q04's late-order map ran per group (128 of q04's 131 ms at SF0.1).
fn test_a_literal_in_the_pair_yield_and_a_key_only_filtered_grouping_run_in_the_aggregate_kernels() {
	cases := {
		'q04-late':   '[?to-map [?for [in \$l \$li] [where [< \$l.cd \$l.rd]] [group-by \$l.ok] [yield (\$key, true)]]]'
		'q22-buyers': '[?to-map [?for [in \$l \$li] [group-by \$l.sk] [yield (\$key, true)]]]'
		'lits':       '[?to-array [?for [in \$l \$li] [group-by \$l.n] [order-by \$key] [yield (\$key, "x", \$count, 7, 2.5e0)]]]'
		'key-only':   '[?to-array [?for [in \$l \$li] [where [> \$l.n 2]] [group-by \$l.ok] [yield (\$key, \$count)]]]'
	}
	before := g_fa_map_runs
	fah_check(cases)
	assert g_fa_map_runs >= before + 4, 'the literal maps were not built from the groups: ${g_fa_map_runs - before} of 4'
}

// (5) a filtered grouping whose aggregate reads an arithmetic binding (TPC-H q11's stock value:
// [where [$present [$map:get $desup $x.ps_suppkey]]] [= $v [* $x.ps_supplycost $x.ps_availqty]]
// [group-by $x.ps_partkey] [yield {ps_partkey: $key, value: [$sum $group/v]}]): the binding is read
// over the kept rows as the grouped pass's arithmetic kernel reads it, a column of its own, and the
// aggregate kernels fold it. Before the fix the kernels read only plain fields, so q11's stock ran
// per group in the grouped pass and its answer was a list of records the next selection walked.
fn test_a_filtered_grouping_over_an_arithmetic_binding_runs_in_the_aggregate_kernels() {
	fah_check({
		'q11-stock':  '[?let [= \$m {1: true, 5: true, 9: true, 13: true, 22: true}] [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.sk]]] [= \$v [* \$l.qty \$l.sk]] [group-by \$l.ok] [yield {ps_partkey: \$key, value: [\$sum \$group/v]}]]]]'
		'int-mul':    '[?to-array [?for [in \$l \$li] [where [> \$l.n 3]] [= \$v [* \$l.n \$l.sk]] [group-by \$l.sk] [yield {k: \$key, s: [\$sum \$group/v], m: [\$max \$group/v]}]]]'
		'cmp-sub':    '[?to-array [?for [in \$l \$li] [where [< \$l.cd \$l.rd]] [= \$v [- \$l.qty 1.5e0]] [group-by \$l.n] [yield (\$key, [\$sum \$group/v])]]]'
	})
}

// (6) a selective filtered grouping whose aggregates read bindings of lookups and conditionals over
// them (TPC-H q12's [= $p [$map:get $prio $l.l_orderkey]] [= $hi [?if [or [= $p "1-URGENT"] …]
// [then 1] [else 0]]] … [yield {…: [$sum $group/hi], …}]): the bindings are read over the kept rows
// only, each a column of its own, and the aggregate kernels fold them. Before the fix the grouped
// pass read every lookup for every row of every chunk — 19 of q12's 21 ms at SF0.1, where its
// [where]s keep 1 % of the rows.
fn test_a_selective_grouping_over_lookup_bindings_runs_in_the_aggregate_kernels() {
	pm := '{0: "1-URGENT", 1: "2-HIGH", 2: "3-MEDIUM", 3: "4-NOT", 4: "5-LOW", 5: "1-URGENT", 6: "2-HIGH"}'
	fah_check({
		'q12-shape':  '[?let [= \$pm ${pm}] [?to-array [?for [in \$l \$li] [where [< \$l.cd \$l.rd]] [where [< \$l.sk 6]] [= \$p [\$map:get \$pm \$l.n]] [= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]] [= \$lo [- 1 [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]]] [group-by \$l.sk] [order-by \$key] [yield {k: \$key, hi: [\$sum \$group/hi], lo: [\$sum \$group/lo]}]]]]'
		'int-lookup': '[?let [= \$w {0: 10, 1: 20, 2: 30, 3: 40, 4: 50, 5: 60, 6: 70}] [?to-array [?for [in \$l \$li] [where [> \$l.sk 30]] [= \$x [\$map:get \$w \$l.n]] [group-by \$l.ok] [yield (\$key, [\$sum \$group/x], \$count)]]]]'
	})
}
