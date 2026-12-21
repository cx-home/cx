module code

import os

// fused_kept_lane_test.v — cx-core-code#309 piece 148 (kept_lane): a summed float binding folded
// for the kept rows only (piece 129, fused_arith_kept.v) keeps its values as the kept rows' own,
// t-th for the t-th kept row, where it wrote each at its row of a fresh chunk-long lane.
//
// The grouped pass reads such a lane at the kept rows only (FlRun.sel), and keeps every chunk's
// lane until the ranges are folded: TPC-H q07 keeps under 1 % of 6 M lineitem rows, yet its $vol
// lanes were ~48 MB of fresh pages, each first written by the scatter one fault at a time — box-1
// arm64, cx build --native of cx-core-code column-engine-a/mine-r65 2d713f10, q07 x20 under
// sample (STREAMS/state/measure/bin/column-engine-a/prof-cea77/q07.s1.sample.txt): fl_arith_kept
// 226 of the workers' 1,881 samples, 101 its own (the scatter's faults) and ~110 in the heap's
// large-span lock (vgc_alloc_large, __ulock_wait).
//
// Now a chunk whose every summed-only float column is such a fold keeps those values compact and
// its run reads them by the kept row's place (no sel); a column read another way (an [$avg], a
// plain field's lane beside it) leaves the chunk on the lanes, as before.

fn fkl_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,g,p,d,q'
	mut x := u64(309140)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 32},${(r >> 5) % 11},${f64((r >> 9) % 10000000) / 100.0:.2f},0.0${(r >> 13) % 10},${i % 50 + 1}'
	}
	return sb.join('\n') + '\n'
}

fn fkl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fkl_head(p string) string {
	pn := p + '.names.csv'
	os.write_file(pn, 'k,n\n3,A\n7,B\n11,C\n') or { panic(err) }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$n0 [\$csv:rows [\$io:open '${pn}' \"r\"]]]\n" +
		'      [= \$nm [?for [in \$r \$n0] [yield {k: [cast \$r.k :int], n: \$r.n}]]]\n' +
		'      [= \$mk [?for-map [in \$z \$nm] [yield-map \$z.k \$z.n]]]\n' +
		"      [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$l [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], g: [cast \$r.g :int], p: [cast \$r.p :float], d: [cast \$r.d :float], q: [cast \$r.q :int]}]]]\n'
}

fn test_a_kept_rows_float_fold_keeps_its_values_compact() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-lane-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_kept_lane_off = false
	}
	p := os.join_path(dir, 'l.csv')
	// 300,000 rows: five chunks
	os.write_file(p, fkl_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// q07's shape: a present lookup keeps three keys of 32, a lookup binding, a [where] on it after
	// (the kept rows narrowed after the fold); 'vwhere' narrows on the fold's own value too.
	// 'avg' and 'plain' read a column another way: the chunk stays on the lanes (none compact).
	w0 := '[where [\$present [\$map:get \$mk \$x.k]]] [= \$s [\$map:get \$mk \$x.k]] [where [not [= \$s "B"]]]'
	cases := {
		'rev':    w0 + ' [= \$v [* \$x.p [- 1 \$x.d]]] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], n: \$count}]'
		'two':    w0 + ' [= \$v [* \$x.p [- 1 \$x.d]]] [= \$u [* \$x.p \$x.q]] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], t: [\$sum \$group/u]}]'
		'vwhere': w0 + ' [= \$v [* \$x.p [- 1 \$x.d]]] [where [> \$v 20000.0e0]] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], n: \$count}]'
		'avg':    w0 + ' [= \$v [* \$x.p [- 1 \$x.d]]] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], a: [\$avg \$group/v]}]'
		'plain':  w0 + ' [= \$v [* \$x.p [- 1 \$x.d]]] [= \$u \$x.p] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], t: [\$sum \$group/u]}]'
	}
	mut kept := u64(0)
	for name, body in cases {
		prog := fkl_head(p) + '  [?to-array [?for [in \$x \$l] ' + body + ']]]'
		walk := fkl_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [2, 4, 7] {
			g_fused_workers = workers
			before := g_fl_kept_lane
			fused := fkl_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			got := g_fl_kept_lane - before
			if name in ['avg', 'plain'] {
				assert got == 0, '${name} on ${workers}: ${got} chunks kept a lane compact beside a column read another way'
			} else if name == 'vwhere' {
				// a [where] on the fold's own value reads the binding as a comparison's operand: the
				// pass may take another path (box-1-cea81: none compact) — the answers alone are read
			} else {
				assert got > 0, '${name} on ${workers}: no chunk kept its kept-row fold compact'
			}
			kept += got
			// the switch: the chunk-long lanes, as before — the same answer
			g_fl_kept_lane_off = true
			b2 := g_fl_kept_lane
			off := fkl_eval(prog, false)
			g_fl_kept_lane_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fl_kept_lane == b2, '${name} on ${workers}: the switch did not hold'
		}
	}
	assert kept > 0
}
