module code

import os

// fused_pres_kept_test.v — cx-core-code#309 (cx pivots TPC-H q04, cx build --native): a
// [?to-map] of a grouping by one int key whose pairs are ($key, LITERAL), its [where]s before the
// group-by,
//
//   [= $late [?to-map [?for [in $l $li] [where [< $l.l_commitdate $l.l_receiptdate]]
//                       [group-by $l.l_orderkey] [yield ($key, true)]]]]
//
// listed every kept row (fs_kept_rows_cmp: 3.8 of q04's 6 million lineitem rows), gathered their
// keys into a list of their own (fj_gather_on) and grouped that list by the keys' offsets
// (fa_dense_groups_par) for a presence map of its distinct keys: at SF1 on box-p (cell box-p-cea29,
// core stack-r12z10, 1 ms samples) fs_kept_range 43, fj_gather_chunks 24 and fa_dense_mark 16 of
// the workers' ms. When the kept rows' keys arrive in non-decreasing order (lineitem by
// l_orderkey) their distinct keys in order ARE the groups in first-appearance order: each worker
// reads its chunks' kept rows' keys (fs_keep_chunk — the selection's own kernels) and keeps each
// key that differs from the one before; the ranges joined in chunk order make the presence map
// (fs_pres_range, fl_pres_kept, g_fs_pres_kept). A kept key below the one before leaves the map
// to the passes above. The answers stay the walker's bytes on 1, 2, 4 and 5 workers and with the
// switch off (CX_FUSED_PRES_KEPT=0, g_fs_pres_kept_off): a comparison of two date texts, a text
// [where], both, a text literal, keys read back present and absent and in the map's own order; a
// key column in no order, an [order-by] after the group-by, no row kept (the passes above).

fn fpk_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,rk,st,c,r'
	mut x := u64(309057)
	mut ok := i64(-300)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// runs of one to seven rows, gaps of one to four between keys
		if i == 0 || r[0] % 4 == 0 {
			ok += i64(r[1] % 4) + 1
		}
		st := if r[2] % 3 == 0 { 'F' } else { 'O' }
		sb << '${ok},${r[3] % 50000},${st},199${r[1] % 7 + 2}-${r[2] % 12 + 1:02}-${r[3] % 28 + 1:02},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[0] % 28 + 1:02}'
	}
	return sb.join('\n') + '\n'
}

fn fpk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_map_of_kept_keys_in_order_reads_each_kept_key_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pres-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_pres_kept_off = false
	}
	p := os.join_path(dir, 'li.csv')
	// five chunks
	os.write_file(p, fpk_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	h := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], rk: [cast \$r.rk :int], st: \$r.st, c: \$r.c, r: \$r.r}]]]\n'
	// the map's size, every key from -310 on read back (present ones and the gaps), its first keys
	// in its own order
	back := '  ([\$count \$m], [?to-array [?for [in \$k [\$range -310 [+ -300 190000]]] [where [\$present [\$map:get \$m \$k]]] [yield \$k]]], [?to-array [?for [in \$e [\$map:keys \$m]] [where [< \$e -200]] [yield \$e]]])]\n'
	// [0] the program, [1] 'kept': the map is made from the kept keys in order
	progs := {
		// q04: a comparison of two date texts
		'q04':   [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.c \$l.r]] [group-by \$l.ok] [yield (\$key, true)]]]]\n' + back, 'kept']
		// a text [where]
		'eq':    [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [= \$l.st "F"]] [group-by \$l.ok] [yield (\$key, 1)]]]]\n' + back, 'kept']
		// a [where] and a comparison, a text literal
		'both':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [= \$l.st "O"]] [where [> \$l.c \$l.r]] [group-by \$l.ok] [yield (\$key, "y")]]]]\n' + back, 'kept']
		// a key column in no order: the passes above
		'rk':    [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.c \$l.r]] [group-by \$l.rk] [yield (\$key, true)]]]]\n' + back, '']
		// an [order-by] after the group-by: the passes above
		'order': [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.c \$l.r]] [group-by \$l.ok] [order-by \$key desc] [yield (\$key, true)]]]]\n' + back, '']
		// no row kept
		'none':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [= \$l.st "X"]] [group-by \$l.ok] [yield (\$key, true)]]]]\n' + back, '']
	}
	for name, q in progs {
		want := fpk_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fs_pres_kept_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				before := g_fs_pres_kept
				agg := g_fused_agg_runs
				got := fpk_eval(q[0], false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer ${got.limit(160)} differs from the walker\'s ${want.limit(160)}'
				if off || q[1] != 'kept' {
					assert g_fs_pres_kept == before, '${name} workers ${w} off ${off}: the map was made from the kept keys'
				} else {
					assert g_fs_pres_kept > before, '${name} workers ${w}: the kept rows were listed, gathered and grouped (aggregate kernels +${g_fused_agg_runs - agg})'
				}
			}
		}
	}
}
