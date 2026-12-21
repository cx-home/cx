module code

import os

// fused_bool_key_test.v — cx-core-code#329: a grouped comprehension whose key (or a key part) is a
// bool field of a shaped record list. SQL's
//
//   SELECT paid, count(*) FROM orders GROUP BY paid
//
// is [?for [in $o $orders] [group-by $o.paid] [yield {paid: $key, c: $count}]] over a bool column.
// fl_vec had no vector for a boolean column (FlVk: text / int / float / dec / decx), so the key's
// vector was none, the grouped scan bailed and the walker built a record a row and held each
// group's items: 415 ms and ~1 GB resident on 1,000,000 cached rows (cx-platform-store#93's store,
// found 12-02 by store-sql-fable100). A bool key part now takes the fused grouped pass on 1 and 4
// workers with the walker's answer, $key still a bool; a bool column read as a value
// ([$first $group/q]) and a bool [where] before the barrier with it.

fn fbk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fbk_csv(dir string, rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'f,n,t,p,q'
	mut x := u64(329)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		sb << '${['A', 'N', 'R'][(x >> 33) % 3]},${(x >> 40) % 1000},${f64((x >> 20) % 100000) / 100.0:.2f},${(x >> 45) % 3 != 0},${(x >> 50) % 5 == 0}'
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fbk_prog(p string, key string, pre string, yield string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, n: [cast \$r.n :int], t: [cast \$r.t :float], p: [= \$r.p "true"], q: [= \$r.q "true"]}]]]\n' +
		'  [?to-array [?for [in \$l \$li] ${pre} [group-by ${key}] [yield ${yield}]]]]\n'
}

// fbk_runs is how many fused passes the program's evaluation counts (the list's own comprehension
// and the aggregate's, when both take one)
fn fbk_runs(prog string) (string, int) {
	runs0 := g_fused_runs
	got := fbk_eval(prog, false)
	return got, int(g_fused_runs - runs0)
}

fn test_a_bool_key_takes_the_fused_grouped_pass_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bool-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fbk_csv(dir, 30000)
	// the passes a text key's grouped comprehension over the same list counts: the bar for each case
	base := fbk_prog(p, '\$l.f', '', '{k: \$key, c: \$count}')
	cases := [
		// cx-core-code#329's statement: SELECT paid, count(*) … GROUP BY paid
		['bool key, count', '\$l.p', '', '{k: \$key, c: \$count}'],
		['bool key, sums', '\$l.p', '[= \$n \$l.n] [= \$t \$l.t]', '{k: \$key, c: \$count, sn: [\$sum \$group/n], st: [\$sum \$group/t]}'],
		['bool key bound', '\$b', '[= \$b \$l.p] [= \$n \$l.n]', '{k: \$key, c: \$count, sn: [\$sum \$group/n]}'],
		['bool and text pair', '(\$l.p, \$l.f)', '[= \$n \$l.n]', '{k: \$key, c: \$count, sn: [\$sum \$group/n]}'],
		['text and two bools', '(\$l.f, \$l.q, \$l.p)', '', '{k: \$key, c: \$count}'],
		['bool where before the barrier', '\$l.p', '[where \$l.q] [= \$n \$l.n]', '{k: \$key, c: \$count, sn: [\$sum \$group/n]}'],
		['first of a bool column', '\$l.f', '[= \$q \$l.q]', '{k: \$key, c: \$count, fq: [\$first \$group/q]}'],
		['first of the bool key', '\$l.p', '[= \$b \$l.p] [= \$n \$l.n]', '{k: \$key, fb: [\$first \$group/b], sn: [\$sum \$group/n]}'],
		['no row kept', '\$l.p', '[where [= \$l.f "Z"]]', '{k: \$key, c: \$count}'],
		['the key read as a bool', '\$l.p', '', '{k: [?if \$key [then "yes"] [else "no"]], c: \$count}'],
	]
	mut bad := []string{}
	for w in [1, 4] {
		g_fused_workers = w
		_, want_runs := fbk_runs(base)
		assert want_runs >= 1, 'on ${w} workers: the text key took no fused pass (the bar is unread)'
		for c in cases {
			prog := fbk_prog(p, c[1], c[2], c[3])
			g_fused_workers = w
			want := fbk_eval(prog, true)
			assert !want.starts_with('ERR') && !want.contains('[err '), '${c[0]}: ${want.limit(200)}'
			got, runs := fbk_runs(prog)
			if got != want {
				bad << '${c[0]} on ${w} workers: the fused answer differs from the walker: ${got.limit(200)} / ${want.limit(200)}'
			}
			if runs < want_runs {
				bad << '${c[0]} on ${w} workers: no fused pass took the grouped comprehension (${runs} passes; a text key ${want_runs})'
			}
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// a bool key's groups are bools: true and 1 are two keys (the walker's type-strict equality), so a
// key pair of an int and a bool never merges them
fn test_a_bool_key_part_is_never_an_int() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bool-key-int-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fbk_csv(dir, 20000)
	// half the rows key on the bool, half on the int 0 / 1 of the same row
	prog := fbk_prog(p, '[?if [< \$l.n 500] [then \$l.p] [else [?if \$l.p [then 1] [else 0]]]]', '',
		'{k: \$key, c: \$count}')
	want := fbk_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('[err '), want.limit(200)
	for w in [1, 4] {
		g_fused_workers = w
		got := fbk_eval(prog, false)
		assert got == want, 'on ${w} workers: ${got.limit(200)} / ${want.limit(200)}'
	}
}
