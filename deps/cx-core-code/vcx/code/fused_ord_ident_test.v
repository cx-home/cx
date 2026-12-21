module code

import os

// fused_ord_ident_test.v — cx-core-code#309 piece 105 (ord_ident; TPC-H q21's $supps and $lates,
// cx build --native): a [?to-map] of a grouping's pairs ($key, an int the kernels fold) with
// nothing after the group-by ([where], [order-by], [limit]) keeps its groups in their own order,
// yet the caller made the order's array — every group's number, 1.5 million ints for q21 — and
// fa_int_to_map walked it twice (each number a group's; each number its own place) before using
// the groups' keys and ints as they are: fa_int_to_map's own samples 31 and the array's 13 of the
// caller's 477 in a profile of q21 x20 on the pieces' tree (cell box-1-cea48, cx build --native,
// box-1 arm64). Such a map is now made before the order's array is, the groups' own order known
// (FaGroups.ord_ident; g_fa_ord_ident counts the maps made so). A [where] on the groups, an
// [order-by] or a [limit] that cuts: the array and its walks, as before. g_fa_ord_ident_off
// (CX_FUSED_ORD_IDENT=0): as before. Every answer the walker's on 1, 4 and 16 workers, on and off.

fn foi_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on (it covers whole ranges of 4, 5 and 16 workers); `bk` = ok x 4,000,000,007
// (an eight-byte key in the same order); `sk` 0 .. 39 (the long run holds 40 values: more than
// the 16 a group's values are compared pairwise), `n` -20 .. 19, `q` 1 .. 50
fn foi_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,bk,sk,n,q,rd,cd'
	mut x := u64(309105)
	mut key := i64(-900)
	mut left := 4
	for i in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 70000 && i < 70010 { 150000 } else { int(r[1] % 9) + 1 }
		}
		left--
		sb << '${key},${key * 4000000007},${r[2] % 40},${i64(r[3] % 40) - 20},${r[1] % 50 + 1},${r[0] % 30},${r[3] % 30}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn foi_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bk: [cast \$r.bk :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

fn test_a_grouping_map_in_the_groups_own_order_makes_no_order_array() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ord-ident-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_ord_ident_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := foi_head(foi_csv(dir))
	back := '  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899], [\$present [\$map:get \$m 999999]],\n   [\$count [?to-array [?for [in \$l \$li] [where [> [\$map:get \$m \$l.ok] 2]] [yield \$l.q]]]])]\n'
	// [0] the program; [1] 'own': the map is made in the groups' own order, no order array
	cases := {
		// q21's $supps: a distinct count a key in order
		'supps':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back, 'own']
		// q21's $lates: the same over a [where]'s rows
		'lates':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back, 'own']
		// the count, an int sum (a key in order, and a key in no order: sk)
		'count':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [group-by \$l.ok] [yield (\$key, \$count)]]]]\n' + back, 'own']
		'isum':   [h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.sk] [yield (\$key, [\$sum \$group/q])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 0], [\$map:get \$m 39], [\$present [\$map:get \$m 40]])]\n', 'own']
		// a [where] on the groups, an [order-by], a [limit] that cuts: the order's array, as before
		'having': [h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [where [> \$count 3]] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back, '']
		'order':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [order-by \$count desc \$key] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back, '']
		'limit':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [limit 500] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back, '']
	}
	for name, c in cases {
		prog := c[0]
		want := foi_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_ord_ident_off = off
			for w in [1, 4, 16] {
				g_fused_workers = w
				before := g_fa_ord_ident
				got := foi_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
				if !off && w > 1 && c[1] == 'own' {
					assert g_fa_ord_ident > before, '${name} workers ${w}: the order\'s array was made and walked'
				}
				if off || c[1] == '' {
					assert g_fa_ord_ident == before, '${name} workers ${w} off ${off}: the map was made with no order array'
				}
			}
		}
	}
}
