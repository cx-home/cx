module code

import os

// fused_bool_agg_test.v — cx-core-code#329, the review rows of the bool_ vector (design-core329a):
// a bool column a grouped comprehension reads as a group's VALUES under every aggregate, and a bool
// column that holds a null as a key part and as a value. The bar of each row is the walker's text —
// its errors included: where the walker refuses a bool under an aggregate, the fused pass answers
// the same refusal (or declines and the walker answers). No row asks for a fused pass here;
// fused_bool_key_test.v reads that.

fn fba_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fba_csv(dir string, rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'f,n,p,q'
	mut x := u64(3290)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		sb << '${['A', 'N', 'R', 'Z'][(x >> 33) % 4]},${(x >> 40) % 1000},${(x >> 45) % 3 != 0},${(x >> 50) % 5 == 0}'
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

// fba_prog: the list $li (f text, n int, p bool, q bool; pn / qn the same bools with a null on the
// rows whose n is under 100 when `nulls`), then the comprehension `comp` over it
fn fba_prog(p string, nulls bool, comp string) string {
	pn := if nulls {
		', pn: [?if [< [cast \$r.n :int] 100] [then null] [else [= \$r.p "true"]]], qn: [?if [< [cast \$r.n :int] 100] [then null] [else [= \$r.q "true"]]]'
	} else {
		''
	}
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, n: [cast \$r.n :int], p: [= \$r.p "true"], q: [= \$r.q "true"]${pn}}]]]\n' +
		'  [?to-array ${comp}]]\n'
}

fn fba_check(p string, nulls bool, cases map[string]string) []string {
	mut bad := []string{}
	for w in [1, 4] {
		for name, comp in cases {
			prog := fba_prog(p, nulls, comp)
			g_fused_workers = w
			want := fba_eval(prog, true)
			runs0 := g_fused_runs
			got := fba_eval(prog, false)
			println('${name} on ${w} workers: ${int(g_fused_runs - runs0)} passes; walker ${want.limit(120)}')
			if got != want {
				bad << '${name} on ${w} workers: the fused answer differs from the walker: ${got.limit(300)} / ${want.limit(300)}'
			}
		}
	}
	return bad
}

fn test_every_aggregate_over_a_bool_group_column_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bool-agg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fba_csv(dir, 30000)
	cases := {
		'sum':             '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [yield {k: \$key, s: [\$sum \$group/q]}]]'
		'max':             '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [yield {k: \$key, m: [\$max \$group/q]}]]'
		'min':             '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [yield {k: \$key, m: [\$min \$group/q]}]]'
		'mean':            '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [yield {k: \$key, m: [\$table:agg \$group/q :mean]}]]'
		'mean skip':       '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [yield {k: \$key, m: [\$table:agg \$group/q :mean {nulls: :skip}]}]]'
		'first and count': '[?for [in \$l \$li] [= \$q \$l.q] [= \$n \$l.n] [group-by \$l.f] [yield {k: \$key, c: \$count, fq: [\$first \$group/q], sn: [\$sum \$group/n]}]]'
		'sum, bool key':   '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.p] [yield {k: \$key, s: [\$sum \$group/q]}]]'
		'max, bool key':   '[?for [in \$l \$li] [= \$q \$l.q] [= \$n \$l.n] [group-by \$l.p] [yield {k: \$key, m: [\$max \$group/q], sn: [\$sum \$group/n]}]]'
		'max of the key':  '[?for [in \$l \$li] [= \$b \$l.p] [group-by \$l.p] [yield {k: \$key, m: [\$max \$group/b], c: \$count}]]'
		'having':          '[?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.f] [where [\$first \$group/q]] [yield {k: \$key, c: \$count}]]'
		'ordered':         '[?for [in \$l \$li] [= \$q \$l.q] [group-by (\$l.f, \$l.p)] [order-by [\$first \$group/q] desc \$count] [yield {k: \$key, c: \$count, fq: [\$first \$group/q]}]]'
		'the values':      '[?for [in \$l \$li] [where [< \$l.n 20]] [= \$q \$l.q] [group-by \$l.p] [yield {k: \$key, g: [?to-array \$group/q]}]]'
	}
	bad := fba_check(p, false, cases)
	assert bad.len == 0, bad.join('\n')
}

fn test_a_bool_column_with_a_null_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bool-null-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fba_csv(dir, 20000)
	cases := {
		'null key':        '[?for [in \$l \$li] [group-by \$l.pn] [yield {k: \$key, c: \$count}]]'
		'null key, sum':   '[?for [in \$l \$li] [= \$n \$l.n] [group-by \$l.pn] [yield {k: \$key, c: \$count, sn: [\$sum \$group/n]}]]'
		'null key part':   '[?for [in \$l \$li] [= \$n \$l.n] [group-by (\$l.f, \$l.pn)] [yield {k: \$key, c: \$count, sn: [\$sum \$group/n]}]]'
		'null bool value': '[?for [in \$l \$li] [= \$q \$l.qn] [group-by \$l.p] [yield {k: \$key, c: \$count, fq: [\$first \$group/q]}]]'
		'null bool where': '[?for [in \$l \$li] [where [= \$l.qn true]] [= \$n \$l.n] [group-by \$l.pn] [yield {k: \$key, c: \$count, sn: [\$sum \$group/n]}]]'
	}
	bad := fba_check(p, true, cases)
	assert bad.len == 0, bad.join('\n')
}
