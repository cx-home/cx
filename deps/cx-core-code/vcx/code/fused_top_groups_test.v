module code

import os

// fused_top_groups_test.v — cx-core-code#309 (the column engine for cx pivots; TPC-H q10, q03): an
// [order-by] followed by a small [limit] keeps the first N groups of the order without sorting
// every group. q10 orders 37,967 customers by their summed revenue for the 20 it yields, q03
// 11,620 orders for 10: the aggregate kernels merge-sorted every group through the keys' compare
// (fa_sort_groups 7 + fa_ord_lt 5 of q10's 52 caller ms, cx build --native, box-p arm64, 1 ms
// samples, cell box-p-cea19 at 56f03b2b) and then cut the first N. One walk that keeps the best N
// so far — a later group enters only when strictly before the last kept, after every kept group
// it does not precede — answers the stable sort's first N: ties stay in group order.
//
// The answers stay the walker's bytes on 1 and 4 workers: a float key descending with ties, an
// int key ascending, two keys, a limit of 1, a limit past the groups (the whole sort), a limit of
// a quarter of the groups (the whole sort).

fn ftg_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 90,000 rows of 9,000 keys `k`; `q` a small int (many equal sums: ties), `v` a float in halves
fn ftg_csv(dir string) string {
	mut sb := []string{cap: 90001}
	sb << 'k,q,v'
	mut x := u64(309022)
	for _ in 0 .. 90000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 9000},${r[1] % 3},${r[2] % 40}.${(r[2] >> 8) % 2 * 5}'
	}
	p := os.join_path(dir, 't.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn ftg_prog(p string, order string, limit string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$t [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n' +
		'  [?to-array [?for [in \$l \$t] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.k] [= \$sq [\$sum \$group/q]] [= \$sv [\$sum \$group/v]]\n' +
		'      [order-by ${order}] ${limit}\n' +
		'      [yield {k: \$key, sq: \$sq, sv: \$sv, c: \$count}]]]]\n'
}

fn test_an_order_with_a_small_limit_keeps_the_first_groups_without_a_whole_sort() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-top-groups-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := ftg_csv(dir)
	// each case: the order keys, the limit clause, and whether the first groups are kept by one walk
	cases := {
		'float-desc': ['\$sv desc', '[limit 20]', 'top']
		'ties':       ['\$sq desc', '[limit 25]', 'top']
		'int-asc':    ['\$sq', '[limit 7]', 'top']
		'two-keys':   ['\$sq desc \$sv', '[limit 30]', 'top']
		'count-key':  ['\$count desc \$key', '[limit 12]', 'top']
		'one':        ['\$sv desc', '[limit 1]', 'top']
		'past':       ['\$sv desc', '[limit 20000]', 'sort']
		'quarter':    ['\$sv desc', '[limit 2250]', 'sort']
		'none':       ['\$sv desc', '', 'sort']
	}
	for name, c in cases {
		prog := ftg_prog(p, c[0], c[1])
		want := ftg_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_agg_runs
			tops0 := g_fa_top_sorts
			got := ftg_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_agg_runs > runs0, '${name} workers ${w}: the aggregate kernels did not answer it'
			if c[2] == 'top' {
				assert g_fa_top_sorts > tops0, '${name} workers ${w}: every group was sorted for a small limit'
			} else {
				assert g_fa_top_sorts == tops0, '${name} workers ${w}: a limit that is not small was kept by the walk'
			}
		}
	}
}
