module code

import os

// fused_having_par_test.v — cx-core-code#309 (the column engine for cx pivots): the [where]s after
// a [group-by] are judged on the workers when the groups are many. TPC-H q18's $big keeps the
// order keys whose quantities sum past 300 — 57 of 1.5 million groups — and the aggregate kernels
// judged every group on the caller's thread (eval_for_comp_fused_agg's loop, fa_having_keeps and
// fa_flt_at: 18 of the caller's 44 serial query ms, cell box-p-cea16, cx build --native, box-p
// arm64). Each worker judges a range of the groups and the kept ones are joined in group order.
//
// The answers stay the walker's bytes on 1 and 4 workers: an int sum, a float sum and a count
// judged, two [where]s, an [order-by] with a [limit] after them, a [?to-map] read back, no group
// kept, every group kept.

fn fhp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 150,000 rows (three chunks): k one of 40,000 keys, q an int 1 .. 50, v a float
fn fhp_csv(dir string) string {
	mut sb := []string{cap: 150001}
	sb << 'k,q,v'
	mut x := u64(309018)
	for _ in 0 .. 150000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 40000 + 1},${r[1] % 50 + 1},${r[2] % 1000}.${r[1] % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fhp_prog(p string, tail string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n' +
		'  ${tail}]\n'
}

fn fhp_arr(clauses string) string {
	return '[?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.k] ${clauses}]]'
}

fn test_the_wheres_after_a_group_by_are_judged_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-having-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_having_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fhp_csv(dir)
	yld := '[yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]'
	progs := [
		fhp_prog(p, fhp_arr('[where [> [\$sum \$group/q] 180]] ${yld}')),
		fhp_prog(p, fhp_arr('[where [> [\$sum \$group/v] 2500.5e0]] [where [<= \$count 6]] ${yld}')),
		fhp_prog(p, fhp_arr('[where [>= \$count 5]] [order-by [\$sum \$group/q] desc \$key] [limit 40] ${yld}')),
		// q18's shape: a [?to-map] of the kept groups, read back
		fhp_prog(p, '[?let [= \$m [?to-map [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.k] [where [> [\$sum \$group/q] 200]] [yield (\$key, [\$sum \$group/q])]]]] ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]])]'),
		fhp_prog(p, fhp_arr('[where [> [\$sum \$group/q] 100000]] ${yld}')),
		fhp_prog(p, '[\$count ${fhp_arr('[where [> \$count 0]] ${yld}')}]'),
	]
	names := ['int-sum', 'float-sum-and-count', 'order-limit', 'to-map', 'none-kept', 'all-kept']
	g_fa_having_min = 5000
	for pi, prog in progs {
		want := fhp_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			agg0 := g_fused_agg_runs
			g_fa_having_par = 0
			got := fhp_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_agg_runs > agg0, '${names[pi]} workers ${w}: the aggregate kernels did not answer it'
			if w > 1 {
				assert g_fa_having_par > 0, '${names[pi]} workers ${w}: the groups were judged on the caller\'s thread'
			} else {
				assert g_fa_having_par == 0, '${names[pi]} workers ${w}: one worker judged its groups in parts'
			}
		}
	}
}
