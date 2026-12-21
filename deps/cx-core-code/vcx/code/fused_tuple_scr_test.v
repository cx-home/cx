module code

import os

// fused_tuple_scr_test.v — cx-core-code#309 (cx pivots TPC-H q20, cx build --native): a map read
// by a tuple of int fields inside a worker's chunk loop — q20's $holders reads $shipped by
// (ps_partkey, ps_suppkey) twice a partsupp row, once in [$present] and once for its value — puts
// its key parts, value indexes, missing marks and int values in the worker's own arrays
// (fused_scratch.v), as the one-key read does (fl_lookup_kept), and probes on the parts' lanes
// (fl_lookup_tuple_lane) as before. fl_vec_kept_scr gave such a read to fl_vec, which made five
// fresh arrays the chunk's rows long from the heap under its one lock: at SF1 on box-p (cell
// box-p-cea29, core 4e21246b, cx build --native, W/sym29) q20's workers spent __ulock_wait 19 and
// __bzero 14 of their 72 ms, 24 of them under fl_lookup_vec. The answers are the walker's bytes
// on 1, 2, 4 and 5 workers (300,000 rows, five chunks; 20,000 tuple keys of 60,000 pairs): q20's
// two reads, a presence alone, an int value, a float value in the yield, rows the map does not
// hold, and CX_FUSED_TUPLE_SCR=0 (g_fl_tuple_scr_off).

fn fts_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// li.csv: 120,000 rows of (pk 0 .. 199, sk 0 .. 299, q 1 .. 50 with quarters, n 1 .. 50);
// ps.csv: 300,000 rows of (pk 0 .. 199, sk 0 .. 299, avail 1 .. 100)
fn fts_csvs(dir string) (string, string) {
	mut x := u64(309065)
	mut li := []string{cap: 120001}
	li << 'pk,sk,q,n'
	for _ in 0 .. 120000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		li << '${r[0] % 200},${r[1] % 300},${r[2] % 50 + 1}.${(r[3] % 4) * 25},${r[3] % 50 + 1}'
	}
	mut ps := []string{cap: 300001}
	ps << 'pk,sk,avail'
	for _ in 0 .. 300000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		ps << '${r[0] % 200},${r[1] % 300},${r[2] % 100 + 1}'
	}
	pl := os.join_path(dir, 'li.csv')
	pp := os.join_path(dir, 'ps.csv')
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	os.write_file(pp, ps.join('\n') + '\n') or { panic(err) }
	return pl, pp
}

fn fts_head(pl string, pp string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], q: [cast \$r.q :float], n: [cast \$r.n :int]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n" +
		'      [= \$ps [?for [in \$r \$r1] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], avail: [cast \$r.avail :int]}]]]\n' +
		// q20's $shipped: a third of the lines, summed by (pk, sk) — about 20,000 of the 60,000 pairs
		'      [= \$shipped [?to-map [?for [in \$l \$li] [where [< \$l.n 18]] [= \$q \$l.q] [group-by (\$l.pk, \$l.sk)] [yield (\$key, [\$sum \$group/q])]]]]\n' +
		'      [= \$counts [?to-map [?for [in \$l \$li] [where [< \$l.n 18]] [group-by (\$l.pk, \$l.sk)] [yield (\$key, \$count)]]]]\n'
}

fn test_a_tuple_keyed_map_read_in_a_chunk_loop_uses_the_workers_arrays() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-tuple-scr-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fl_tuple_scr_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	pl, pp := fts_csvs(dir)
	h := fts_head(pl, pp)
	// [0] the program, [1] 'scr': the tuple read goes in the worker's arrays
	progs := {
		// q20's $holders: the two reads, grouped, in a [?to-map] read back
		'q20':    [
			h +
			'      [= \$m [?to-map [?for [in \$x \$ps] [where [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]] [where [> \$x.avail [* 0.5e0 [\$map:get \$shipped (\$x.pk, \$x.sk)]]]] [group-by \$x.sk] [yield (\$key, true)]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:keys \$m]])]\n',
			'scr',
		]
		// a presence alone, the rows counted by key
		'pres':   [
			h +
			'  [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]] [group-by \$x.pk] [yield {k: \$key, c: \$count}]]]]\n',
			'scr',
		]
		// an int value compared
		'int':    [
			h +
			'  [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$counts (\$x.pk, \$x.sk)]]] [where [> [\$map:get \$counts (\$x.pk, \$x.sk)] 2]] [group-by \$x.sk] [yield {k: \$key, c: \$count}]]]]\n',
			'scr',
		]
		// the float value in the yield, every kept row
		'yield':  [
			h +
			'  [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]] [where [< \$x.avail 3]] [yield {pk: \$x.pk, sk: \$x.sk, s: [\$map:get \$shipped (\$x.pk, \$x.sk)]}]]]]\n',
			'',
		]
	}
	for name, q in progs {
		want := fts_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fl_tuple_scr
			got := fts_eval(q[0], false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if q[1] == 'scr' {
				assert g_fl_tuple_scr > before, '${name} workers ${w}: the tuple read made fresh arrays (fl_vec; tuple lanes ${g_fl_tuple_lanes})'
			}
		}
	}
	// CX_FUSED_TUPLE_SCR=0: fl_vec's fresh arrays, the same answers
	g_fl_tuple_scr_off = true
	for name, q in progs {
		want := fts_eval(q[0], true)
		g_fused_workers = 4
		before := g_fl_tuple_scr
		got := fts_eval(q[0], false)
		assert got == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fl_tuple_scr == before, '${name} off: read into the worker\'s arrays with the switch off'
	}
}
