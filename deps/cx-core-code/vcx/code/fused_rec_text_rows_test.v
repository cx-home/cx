module code

import os

// fused_rec_text_rows_test.v — cx-core-code#309 piece 102 (rec_text_rows; TPC-H q18's c_name, cx
// build --native): piece 87 keeps a text value map's rows beside the lazy map
// ([?for-map [in $c $customer] [yield-map $c.c_custkey $c.c_name]]: each key's list row, no text
// read) until a kernel reads the map — but q18's one reader, the record yield of its ordered,
// limited comprehension ({c_name: [$map:get $names $o.o_custkey], …}), planned the lookup as a
// kernel column (fs_rec_outs: fl_lookup_of), which made the text table of all 150,000 names
// (an index of the distinct texts, a node each: 4.4 of q18's ~15 ms, per-binding phases, cell
// box-p-cea36) for the 100 rows the yield writes. A record yield's lookup of such a map by an int
// field is now read from the row table for the kept rows alone — the key's row, its text cell
// (g_fs_rec_trows counts the yields' columns read so) — when they are few beside the map; the
// text table is made, as before, when they are many. g_fs_rec_trow_off
// (CX_FUSED_REC_TEXT_ROWS=0): planned as a kernel column, as before. Every answer the walker's on
// 1 and 4 workers, on and off.

fn frx_ftr_csv(rows int, distinct int, step int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,n,i'
	mut x := u64(309087)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i / step * 2 + 1},Customer#${(i % distinct):09},${r % 977}'
	}
	return sb.join('\n') + '\n'
}

fn frx_ftr_lines(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,q'
	mut x := u64(309088)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 24000 + 1},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn frx_ftr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_record_yield_reads_a_text_maps_rows_for_its_kept_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rec-text-rows-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_text_rows_off = false
	}
	pu := os.join_path(dir, 'u.csv')
	pd := os.join_path(dir, 'd.csv')
	pt := os.join_path(dir, 't.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(pu, frx_ftr_csv(12000, 12000, 1)) or { panic(err) }
	os.write_file(pd, frx_ftr_csv(12000, 11400, 1)) or { panic(err) }
	// a key two rows hold: the walker's refusal
	os.write_file(pt, frx_ftr_csv(12000, 12000, 2)) or { panic(err) }
	os.write_file(pl, frx_ftr_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$u0 [\$csv:rows [\$io:open '${pu}' \"r\"]]]\n      [= \$us [?for [in \$r \$u0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$d0 [\$csv:rows [\$io:open '${pd}' \"r\"]]]\n      [= \$ds [?for [in \$r \$d0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$t0 [\$csv:rows [\$io:open '${pt}' \"r\"]]]\n      [= \$ts [?for [in \$r \$t0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	// [0] the program; [1] 'rows': the yield reads the row table, no text table made
	cases := {
		// q18: every text distinct, read by the yield of an ordered, limited comprehension
		'q18':   ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 40]] [order-by \$o.i desc \$o.k] [limit 20]
				[yield {n: [\$map:get \$m \$o.k], k: \$o.k}]]]',
			'rows']
		// a [where] that keeps a few rows, no [limit]
		'few':   ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 3]] [yield {k: \$o.k, n: [\$map:get \$m \$o.k], i: \$o.i}]]]',
			'rows']
		// every row kept: the text table, as before
		'all':   ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			[\$count [?to-array [?for [in \$o \$us] [where [>= \$o.i 0]] [yield {k: \$o.k, n: [\$map:get \$m \$o.k]}]]]]',
			'']
		// a kept row whose key the map does not hold: the walker's answer
		'miss':  ['[= \$m [?for-map [in \$o \$us] [where [< \$o.i 500]] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 3]] [yield {k: \$o.k, n: [?else [\$map:get \$m \$o.k] "-"]}]]]',
			'']
	}
	for name, c in cases {
		prog := head + '      ' + c[0] + ']'
		walk := frx_ftr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fs_rec_trow_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fs_rec_trows
				filled := g_fm_text_rows_filled
				fused := frx_ftr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
				if off {
					assert g_fs_rec_trows == before, '${name} on ${workers} off: the yield read the row table'
				} else if c[1] == 'rows' {
					assert g_fs_rec_trows > before, '${name} on ${workers}: the yield planned the lookup as a kernel column'
					assert g_fm_text_rows_filled == filled, '${name} on ${workers}: the text table was made for the yield\'s few rows'
				}
			}
		}
	}
	g_fs_rec_trow_off = false
}
