module code

import os

// fused_kept_dense_test.v — cx-core-code#309 T8 (design-core309f re-plan 3, piece P8 kept_dense):
// a grouping whose text [where] precedes its barrier is answered by fl_agg_filtered, which
// selects the kept rows, gathers them and hands the aggregate kernels a second plan over them.
// That plan cleared the row filter it had applied (sf, cmps, lookups) but not where_at, so
// fa_dense_ok saw a [where] that had already been applied and refused the dense route: TPC-H
// q13's per-customer count of the orders whose comment passes the text test
//
//   [?to-map [?for [in $o $orders] [where [not [?let [= $ps [$str:split-limit $o.o_comment
//     "special" 1]] [and [= [$count $ps] 2] [$contains [$nth $ps 2] "requests"]]]]]
//     [group-by $o.o_custkey] [yield ($key, $count)]]]
//
// took the int key's run route (a code twice, 16 partitions' runs, a hash fold) where one
// count per key offset answers it. With the plan carrying no where_at the dense route is taken;
// the bytes are the walker's at every worker count. CX_FUSED_KEPT_DENSE=0 / g_fa_kept_dense_off
// keep the run route (a measurement reads both).
//
// The other shapes fl_agg_filtered answers today (TPC-H q04's $late and $ans, q15's $rev, q20's
// $shipped and $holders, q11's $stock) are read with the switch on and off: the walker's bytes
// each way and the same route counters, or — where fa_dense_ok admits the shape on its own terms
// once the applied [where] is gone (a [where] the sweep reads, a ($key, true) or count yield by
// one int key) — a move into the dense family only, named by a KEPT-DENSE-ADMITTED line.

const fkd_prios = ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']

fn fkd_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,cm,pk,sk,d,q,pr'
	words := ['carefully', 'special', 'requests', 'final', 'deposits', 'quickly', 'ironic',
		'packages', 'pending', 'accounts']
	mut x := u64(309008)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ck: q13's o_custkey — about ten rows a key over 1..3 * rows / 20, a third of the keys
		// never met (TPC-H's customers with no order), scattered over the rows
		ck := (r % u64(rows / 10)) * 3 / 2 + 1
		// cm: a comment of three to six words; about one in eight holds 'special' then 'requests'
		mut cm := []string{}
		for w in 0 .. 3 + int((r >> 7) % 4) {
			cm << words[int((r >> (11 + 3 * w)) % u64(words.len))]
		}
		cm_s := cm.join(' ')
		pk := (r >> 5) % 2000 + 1
		sk := (r >> 17) % 100 + 1
		d := '199${(r >> 9) % 7 + 1}-0${(r >> 13) % 9 + 1}-1${(r >> 3) % 9}'
		q := (r >> 21) % 50 + 1
		pr := fkd_prios[int((r >> 25) % 5)]
		sb << '${i + 1},${ck},${cm_s},${pk},${sk},${d},${q},${pr}'
	}
	return sb.join('\n') + '\n'
}

fn fkd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// FkdRoute is the route counters of the aggregate kernels a query moved.
struct FkdRoute {
	dense    u64
	int_runs u64
	run_grp  u64
	pres     u64
	agg      u64
}

fn fkd_route() FkdRoute {
	return FkdRoute{
		dense:    g_fa_dense_runs
		int_runs: g_fa_int_runs
		run_grp:  g_fa_run_groups
		pres:     g_fa_pres_maps
		agg:      g_fused_agg_runs
	}
}

fn fkd_moved(a FkdRoute, b FkdRoute) FkdRoute {
	return FkdRoute{
		dense:    b.dense - a.dense
		int_runs: b.int_runs - a.int_runs
		run_grp:  b.run_grp - a.run_grp
		pres:     b.pres - a.pres
		agg:      b.agg - a.agg
	}
}

fn fkd_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], cm: \$r.cm, pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], d: \$r.d, q: [cast \$r.q :float], pr: \$r.pr}]]]\n"
}

const fkd_q13 = '[?to-map [?for [in \$x \$o] [where [not [?let [= \$ps [\$str:split-limit \$x.cm "special" 1]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "requests"]]]]] [group-by \$x.ck] [yield (\$key, \$count)]]]'

fn test_q13s_kept_count_takes_the_dense_route() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-dense-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_kept_dense_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 240,000 rows: five chunks, past the two-chunk floor of the workers' passes and the parallel route
	os.write_file(p, fkd_csv(240000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fkd_head(p)
	qs := {
		// q13's $per, whole (its entries in first-appearance order) and read back by key
		'q13-map': fkd_q13
		'q13-get': '[= \$per ${fkd_q13}] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 100, 9999, 22500, 22501, 30000]] [yield [?else [\$map:get \$per \$k] 0]]]]'
		'q13-arr': '[?to-array [?for [in \$x \$o] [where [not [?let [= \$ps [\$str:split-limit \$x.cm "special" 1]] [and [= [\$count \$ps] 2] [\$contains [\$nth \$ps 2] "requests"]]]]] [group-by \$x.ck] [yield {k: \$key, n: \$count}]]]'
	}
	mut walks := map[string]string{}
	for name, q in qs {
		walk := fkd_eval(head + '  ' + q + ']', true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		walks[name] = walk
	}
	for workers in [1, 4, 18] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  ' + q + ']'
			g_fa_kept_dense_off = false
			a := fkd_route()
			fused := fkd_eval(prog, false)
			on := fkd_moved(a, fkd_route())
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert on.agg > 0, '${name} on ${workers}: the aggregate kernels did not answer'
			assert on.dense > 0, '${name} on ${workers}: q13\'s kept count was not grouped by offset (dense ${on.dense}, int runs ${on.int_runs}, run groups ${on.run_grp})'
			assert on.int_runs == 0, '${name} on ${workers}: q13\'s kept count took the int key\'s run route'
			// the switch off: today's route, the same bytes
			g_fa_kept_dense_off = true
			b := fkd_route()
			old := fkd_eval(prog, false)
			off := fkd_moved(b, fkd_route())
			g_fa_kept_dense_off = false
			assert walks[name] == old, '${name} on ${workers} (switch off): ${old.limit(160)}'
			assert off.dense == 0, '${name} on ${workers}: the switch off still took the dense route'
		}
	}
}

// the shapes fl_agg_filtered answers today besides q13's: with the switch on and off, the same
// bytes (the walker's) and the same route counters, or a move into the dense family only
fn test_the_other_kept_shapes_keep_their_routes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-dense2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_kept_dense_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fkd_csv(240000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fkd_head(p)
	qs := {
		// q04's $late: a comparison [where], an int key, ($key, true)
		'q04-late':    '[?to-map [?for [in \$x \$o] [where [< \$x.d "1995-05-15"]] [group-by \$x.ck] [yield (\$key, true)]]]'
		// q04's $ans: two range [where]s and a text key's count
		'q04-ans':     '[?to-array [?for [in \$x \$o] [where [>= \$x.d "1993-07-01"]] [where [< \$x.d "1996-10-01"]] [group-by \$x.pr] [order-by \$key] [yield {k: \$key, n: \$count}]]]'
		// q15's $rev: range [where]s, a computed binding summed by an int key
		'q15-rev':     '[?to-map [?for [in \$x \$o] [where [>= \$x.d "1994-01-01"]] [where [< \$x.d "1996-04-01"]] [= \$v [* \$x.q 2.5e0]] [group-by \$x.sk] [yield (\$key, [\$sum \$group/v])]]]'
		// q20's $shipped: range [where]s, a tuple key, a sum
		'q20-shipped': '[?to-map [?for [in \$x \$o] [where [>= \$x.d "1994-01-01"]] [where [< \$x.d "1995-01-01"]] [= \$q \$x.q] [group-by (\$x.pk, \$x.sk)] [yield (\$key, [\$sum \$group/q])]]]'
		// q20's $holders shape: a [where] then an int key's presence
		'q20-holders': '[?to-map [?for [in \$x \$o] [where [> \$x.q 25.0e0]] [group-by \$x.sk] [yield (\$key, true)]]]'
		// q11's $stock shape: a [where], a computed binding, an int key's sum
		'q11-stock':   '[?to-array [?for [in \$x \$o] [where [< \$x.sk 9]] [= \$v [* \$x.q \$x.q]] [group-by \$x.pk] [yield {k: \$key, value: [\$sum \$group/v]}]]]'
		// a count by an int key behind a comparison [where] (no text test)
		'cmp-count':   '[?to-map [?for [in \$x \$o] [where [< \$x.d "1995-05-15"]] [group-by \$x.ck] [yield (\$key, \$count)]]]'
	}
	for name, q in qs {
		prog := head + '  ' + q + ']'
		walk := fkd_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			g_fa_kept_dense_off = false
			a := fkd_route()
			on_s := fkd_eval(prog, false)
			on := fkd_moved(a, fkd_route())
			g_fa_kept_dense_off = true
			b := fkd_route()
			off_s := fkd_eval(prog, false)
			off := fkd_moved(b, fkd_route())
			g_fa_kept_dense_off = false
			println('KEPT-DENSE ${name} workers ${workers}: on dense ${on.dense} int-runs ${on.int_runs} run-groups ${on.run_grp} pres ${on.pres} agg ${on.agg} | off dense ${off.dense} int-runs ${off.int_runs} run-groups ${off.run_grp} pres ${off.pres} agg ${off.agg}')
			assert on_s == walk, '${name} on ${workers}: ${on_s.limit(160)} differs from the walker\'s'
			assert off_s == walk, '${name} on ${workers} (switch off): ${off_s.limit(160)}'
			if on != off {
				// moved: only into the dense family — the shape fa_dense_ok admits on its own
				// terms once the plan carries no applied [where] (a grouping by offset, or the
				// presence map of one, fa_pres_bits_map), never onto another route
				assert on.agg == off.agg && on.int_runs <= off.int_runs && on.run_grp <= off.run_grp
					&& on.dense + on.pres > off.dense + off.pres, '${name} on ${workers}: the route moved off the dense family — on ${on} / off ${off}'
				println('KEPT-DENSE-ADMITTED ${name} workers ${workers}')
			}
		}
	}
}
