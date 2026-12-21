module code

import os

// fused_cond_dict_test.v — cx-core-code#309 piece 113 (cond_dict; TPC-H q12's $hi / $lo, cx build
// --native): a conditional's comparison of a text lookup with a text literal,
//
//   [= $p [$map:get $prio $l.l_orderkey]]
//   [= $hi [?if [or [= $p "1-URGENT"] [= $p "2-HIGH"]] [then 1] [else 0]]]
//
// compared the two texts row by row (fl_cond_rows: fl_cmp_keeps, sf_cmp_text's memcmp) though
// the lookup's rows read one of its few values (FlVec.lids into .ltxt: five priorities). In a
// profile of q12 x20 (box-1-cea50, column-engine-a/next-r52, cx build --native, box-1 arm64)
// fl_if_vec read 59 of the caller's 205 samples, fl_cond_rows 46, fl_cmp_keeps 26 of them. The
// comparison is now answered once a value the chunk's rows read (a memo a value index) when the
// lookup's values are no more than the chunk's rows (g_fl_cond_dict counts the comparisons
// answered so). g_fl_cond_dict_off (CX_FUSED_COND_DICT=0): row by row, as before. Every answer
// the walker's on 1 and 4 workers, on and off: equality under [or], an order, a [not], a
// lookup that misses some keys (those rows the walker's), two texts of the rows (row by row).

// 30,000 rows: `a` 0 .. 29,999, `k` = a scattered over the same range, `pr` one of five
// priorities, `s` one of seven ship modes, `n` 0 .. 90
fn fcd_csv(rows int) string {
	prs := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	modes := ['MAIL', 'SHIP', 'AIR', 'RAIL', 'TRUCK', 'FOB', 'REG AIR']
	mut sb := []string{cap: rows + 1}
	sb << 'a,k,pr,s,n'
	mut x := u64(309113)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${(i64(i) * 7919) % rows},${prs[int(r % 5)]},${modes[int((r >> 8) % 7)]},${r % 91}'
	}
	return sb.join('\n') + '\n'
}

fn fcd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_text_lookup_compared_with_a_literal_is_answered_once_a_value() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cond-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_cond_dict_off = false
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fcd_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], k: [cast \$r.k :int], pr: \$r.pr, s: \$r.s, n: [cast \$r.n :int]}]]]\n      [= \$prio [?for-map [in \$o \$rs] [yield-map \$o.a \$o.pr]]]\n      [= \$part [?for-map [in \$o \$rs] [where [< \$o.n 60]] [yield-map \$o.a \$o.pr]]]\n"
	grp := '[group-by \$l.s] [order-by \$key] [yield {s: \$key, hi: [\$sum \$group/hi], lo: [\$sum \$group/lo]}]]]'
	progs := {
		'q12':   ['[?to-array [?for [in \$l \$rs] [where [< \$l.n 70]] [= \$p [\$map:get \$prio \$l.k]] [= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]] [= \$lo [- 1 [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]]] ${grp}', 'dict']
		'order': ['[?to-array [?for [in \$l \$rs] [= \$p [\$map:get \$prio \$l.k]] [= \$hi [?if [< \$p "3"] [then \$l.n] [else 0]]] [= \$lo [?if [>= "2-HIGH" \$p] [then 1] [else 2]]] ${grp}', 'dict']
		'not':   ['[?to-array [?for [in \$l \$rs] [= \$p [\$map:get \$prio \$l.k]] [= \$hi [?if [not [= \$p "5-LOW"]] [then 1] [else 0]]] [= \$lo [?if [and [= \$p "5-LOW"] [> \$l.n 40]] [then 1] [else 0]]] ${grp}', 'dict']
		'miss':  ['[?to-array [?for [in \$l \$rs] [= \$p [\$map:get \$part \$l.k]] [= \$hi [?if [= \$p "1-URGENT"] [then 1] [else 0]]] [= \$lo \$l.n] ${grp}', '']
		'rows':  ['[?to-array [?for [in \$l \$rs] [= \$p [\$map:get \$prio \$l.k]] [= \$hi [?if [= \$p \$l.pr] [then 1] [else 0]]] [= \$lo \$l.n] ${grp}', 'none']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fcd_eval(prog, true)
		if name != 'miss' {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for off in [false, true] {
			g_fl_cond_dict_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fl_cond_dict
				fused := fcd_eval(prog, false)
				assert walk == fused, '${name} on ${workers} cond_dict off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off || q[1] == 'none' {
					assert g_fl_cond_dict == before, '${name} on ${workers} off ${off}: a comparison was answered by value'
				} else if q[1] == 'dict' {
					assert g_fl_cond_dict > before, '${name} on ${workers}: no comparison was answered by value'
				}
			}
		}
	}
}
