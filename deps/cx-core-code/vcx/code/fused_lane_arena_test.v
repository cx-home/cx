module code

import os

// fused_lane_arena_test.v — cx-core-code#309 (cx pivots TPC-H q01, cx build --native): a grouped
// pass's summed float arithmetic,
//
//   [?for [in $l $li] [where [<= $l.l_shipdate "1998-09-02"]]
//     [= $dp [* $l.l_extendedprice [- 1 $l.l_discount]]] [= $ch [* $dp [+ 1 $l.l_tax]]]
//     [group-by ($l.l_returnflag, $l.l_linestatus)] [yield {…, sdp: [$sum $group/dp], sch: [$sum $group/ch]}]]
//
// writes each binding's values a chunk into a lane the range keeps until its fold (fl_lane_fold).
// Each lane was its own array of the chunk's rows — 512 KB of f64 at 65,536 rows, from the heap's
// large spans: taken under the heap's one lock by every worker and zero-filled. At SF1 on box-p
// (cell box-p-cea28, core b5fa5153, 1 ms samples) q01's 16 scan workers spent 31 of their 111 ms
// waiting for that lock under the float step's array and 18 zero-filling it; q07's 12 of 75. A
// worker takes its float steps' lanes from blocks of its own (FlArena): after its first chunk one
// block for the rest of its range at the most a chunk took a row (g_fl_arena_lanes). The answers
// stay the walker's bytes on 1 and 4 workers: q01's and q07's forms, a float by an int, a mean, a
// product under a sum (FMA-1), a comparison's operand, an int fold, no row kept.

fn fla_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,t,q,st,d,p,disc,tax'
	mut x := u64(309046)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		st := if r[1] % 2 == 0 { 'F' } else { 'O' }
		sb << '${i + 1},${r[0] % 7 + 10},${r[1] % 50 + 1},${st},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[4] % 28 + 1:02},${f64(r[2] % 1000000) / 100.0:.2f},0.0${r[0] % 10},0.0${r[3] % 9}'
	}
	return sb.join('\n') + '\n'
}

fn fla_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fla_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], t: [cast \$r.t :int], q: [cast \$r.q :int], st: \$r.st, d: \$r.d, p: [cast \$r.p :float], disc: [cast \$r.disc :float], tax: [cast \$r.tax :float]}]]]\n"
}

fn test_a_scan_worker_takes_its_float_lanes_from_its_own_blocks() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lane-arena-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_arena_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// seven chunks: on four workers three ranges hold two chunks each
	os.write_file(p, fla_csv(400000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fla_head(p)
	// [0] the program, [1] 'arena': the pass takes a lane from a worker's block
	progs := {
		// q01: most rows kept, three summed float columns, two of them folds of folds
		'q01':   ['[?to-array [?for [in \$c \$o] [where [<= \$c.d "1998-09-02"]] [= \$pp \$c.p] [= \$dp [* \$c.p [- 1 \$c.disc]]] [= \$ch [* [* \$c.p [- 1 \$c.disc]] [+ 1 \$c.tax]]] [group-by (\$c.st, \$c.t)] [order-by \$key] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], sp: [\$sum \$group/pp], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch], n: \$count}]]]', 'arena']
		// q07: one summed fold, two [where]s that keep most rows (q07's grouping of its joined rows;
		// [where]s that keep fewer than half gather the kept rows first and their float steps are
		// read over those by fl_calc_vecs, which takes no lane — the 'few' form)
		'q07':   ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1993-01-01"]] [where [<= \$c.d "1998-12-31"]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, rev: [\$sum \$group/vol], n: \$count}]]]', 'arena']
		'few':   ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1995-01-01"]] [where [<= \$c.d "1996-12-31"]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, rev: [\$sum \$group/vol], n: \$count}]]]', '']
		// a float by an int field: the ints widened (four rows in five kept)
		'mixed': ['[?to-array [?for [in \$c \$o] [where [<= \$c.q 40]] [= \$v [* \$c.p \$c.q]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]', 'arena']
		// a mean beside a sum of the same fold
		'mean':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1997-01-01"]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by \$c.st] [order-by \$key] [yield {st: \$key, m: [\$avg \$group/vol], s: [\$sum \$group/vol]}]]]', '']
		// a product under a sum (one rounding a row, FMA-1)
		'fma':   ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1997-01-01"]] [= \$v [+ \$c.tax [* \$c.p \$c.disc]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v]}]]]', '']
		// a comparison reads a fold, then the fold summed
		'cmp':   ['[?to-array [?for [in \$c \$o] [where [> [* \$c.p [- 1 \$c.disc]] 9000.0e0]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, rev: [\$sum \$group/vol], n: \$count}]]]', '']
		// an int fold: no float lane
		'int':   ['[?to-array [?for [in \$c \$o] [where [= \$c.st "O"]] [= \$v [* \$c.q [+ \$c.t 1]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v]}]]]', '']
		// no row kept
		'none':  ['[?to-array [?for [in \$c \$o] [where [> \$c.d "2001-01-01"]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, rev: [\$sum \$group/vol]}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fla_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_arena_lanes
			agg := g_fused_agg_runs
			fused := fla_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'arena' {
				assert g_fl_arena_lanes > before, '${name} on ${workers}: no lane came from a worker\'s block (aggregate kernels +${g_fused_agg_runs - agg})'
			}
		}
		// the switch: an array a lane, the same bytes
		g_fl_arena_off = true
		g_fused_workers = 4
		before := g_fl_arena_lanes
		fused := fla_eval(prog, false)
		g_fl_arena_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_arena_lanes == before, '${name} off: a lane came from a block'
	}
}
