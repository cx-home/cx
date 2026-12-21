module code

import os

// fused_const_key_test.v — cx-platform-store#93: a whole-table aggregate. SQL's
// `SELECT count(*), sum(n) FROM t` is a grouped comprehension on a constant key,
//
//   [?for [in $l $li] [group-by 0] [yield {c: $count, sn: [$sum $group/n]}]]
//
// one group of every row (an int literal key). The column engine's grouped pass took a key of fields, bindings and
// lookups only, so this one fell to the walker, which builds a record a row and holds the whole
// list as the one group's items: on a 1,000,000-row cached table count(*) took 120 ms and left
// 80 MB behind it (the bar's standing 157 MB). A literal key is one group: the fused pass takes
// it, on 1 and 4 workers, with the walker's answer.

fn fck_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fck_csv(dir string, rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'f,n,t'
	mut x := u64(93)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		sb << '${['A', 'N', 'R'][(x >> 33) % 3]},${(x >> 40) % 1000},${f64((x >> 20) % 100000) / 100.0:.2f}'
	}
	p := os.join_path(dir, 't.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fck_prog(p string, key string, pre string, yield string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, n: [cast \$r.n :int], t: [cast \$r.t :float]}]]]\n' +
		'  [?to-array [?for [in \$l \$li] ${pre} [group-by ${key}] [yield ${yield}]]]]\n'
}

fn test_a_whole_table_aggregate_on_a_constant_key_takes_the_fused_pass_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-const-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fck_csv(dir, 30000)
	cases := [
		['count', '0', '', '{c: \$count}'],
		['count and int sum', '0', '[= \$n \$l.n]', '{c: \$count, sn: [\$sum \$group/n]}'],
		['count, sums and the key', '0', '[= \$n \$l.n] [= \$t \$l.t]', '{k: \$key, c: \$count, sn: [\$sum \$group/n], st: [\$sum \$group/t]}'],
		['filtered count', '0', '[where [= \$l.f "A"]]', '{c: \$count}'],
		['a pair of constant and field', '(0, \$l.f)', '[= \$n \$l.n]', '{k: \$key, c: \$count, sn: [\$sum \$group/n]}'],
		['no row kept', '0', '[where [= \$l.f "Z"]]', '{c: \$count}'],
		['a row element of the count', '0', '', '[row count=\$count]'],
		['a row element, bound sum', '0', '[= \$n \$l.n]', '[row count=\$count sn=[\$sum \$group/n]]'],
	]
	mut bad := []string{}
	for c in cases {
		prog := fck_prog(p, c[1], c[2], c[3])
		want := fck_eval(prog, true)
		assert !want.starts_with('ERR'), '${c[0]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			got := fck_eval(prog, false)
			if got != want {
				bad << '${c[0]} on ${w} workers: fused answer differs from the walker: ${got} / ${want}'
			}
			// two passes: the list's own comprehension (the csv rows cast) and the aggregate
			if g_fused_runs < runs0 + 2 {
				bad << '${c[0]} on ${w} workers: no fused pass took the aggregate (${g_fused_runs - runs0} of 2 passes)'
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
}
