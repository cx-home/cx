module code

import os

// fused_text_rows_test.v — cx-core-code#309 piece 87 (text_rows; TPC-H q18, cx build --native):
//   [= $names [?for-map [in $c $customer] [yield-map $c.c_custkey $c.c_name]]]
// is a lazy map whose value is a utf8 column (150,000 distinct names). Its lookup table placed every
// key and read every row's text into an index of the distinct texts, a node made for each — $names
// 4.4 of q18's ~15 ms (per-binding phases, cell box-p-cea36, cx build --native, box-p arm64) — and
// q18 reads 100 of them, by the yield of an ordered, limited comprehension. The table now holds
// each key's row only (the record map's placement, fm_rec_place); the walker's [$map:get M K]
// (fl_pre_get) reads the row's cell, and a kernel that reads the table (a grouping by the lookup, a
// [where] on it) has the text table made then, as before. g_fm_text_rows counts the row tables
// made, g_fm_text_rows_filled the text tables made from them; g_fm_text_rows_off: the text table at
// once, as before. Every answer the walker's on 0, 1 and 4 workers, on and off.

fn ftr_csv(rows int, distinct int, step int) string {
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

fn ftr_lines(rows int) string {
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

fn ftr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_text_value_map_keeps_its_keys_rows_until_a_kernel_reads_it() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-text-rows-${os.getpid()}')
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
	os.write_file(pu, ftr_csv(12000, 12000, 1)) or { panic(err) }
	os.write_file(pd, ftr_csv(12000, 11400, 1)) or { panic(err) }
	// a key two rows hold: the walker's refusal
	os.write_file(pt, ftr_csv(12000, 12000, 2)) or { panic(err) }
	os.write_file(pl, ftr_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$u0 [\$csv:rows [\$io:open '${pu}' \"r\"]]]\n      [= \$us [?for [in \$r \$u0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$d0 [\$csv:rows [\$io:open '${pd}' \"r\"]]]\n      [= \$ds [?for [in \$r \$d0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$t0 [\$csv:rows [\$io:open '${pt}' \"r\"]]]\n      [= \$ts [?for [in \$r \$t0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	// each case: [0] its program, [1] the row tables made on, [2] the text tables made from them,
	// [3] 'lazy': no text cell read on (g_fm_text_cells)
	cases := {
		// q18: every text distinct, read by the yield of an ordered, limited comprehension
		'q18':     ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 40]] [order-by \$o.i desc \$o.k] [limit 20]
				[yield {n: [\$map:get \$m \$o.k], k: \$o.k}]]]',
			'1', '0', 'lazy']
		// the map of a [where]'s rows; keys it holds, keys it does not, a key of another kind
		'where':   ['[= \$m [?for-map [in \$o \$us] [where [< \$o.i 500]] [yield-map \$o.k \$o.n]]]
			([?to-array [?for [in \$k [1, 2, 3, 5, 7, 999, 23999, 24001, -1]] [yield (\$k, [\$present [\$map:get \$m \$k]], [\$map:get \$m \$k])]]],
			 [\$present [\$map:get \$m "7"]])',
			'1', '0', 'lazy']
		// a grouping by the lookup's text (its identity): the kernel reads the text table
		'group':   ['[= \$m [?for-map [in \$o \$ds] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.ok]]] [= \$c \$l.q]
				[group-by [\$map:get \$m \$l.ok]] [order-by \$key] [yield {n: \$key, s: [\$sum \$group/c]}]]]',
			'1', '1', '']
		// a read from the row table, then the entries, then a read again
		'entries': ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			([\$map:get \$m 7], [\$count [\$map:values \$m]], [\$map:get \$m 9], [\$map:get \$m 8])',
			'1', '0', '']
		// a key two rows hold: the walker's refusal, no table kept
		'dup':     ['[= \$m [?for-map [in \$o \$ts] [yield-map \$o.k \$o.n]]]
			[\$map:get \$m 7]',
			'0', '0', '']
	}
	for name, c in cases {
		prog := head + '  ' + c[0] + ']'
		walk := ftr_eval(prog, true)
		if name != 'dup' {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [0, 1, 4] {
			g_fused_workers = workers
			rows := g_fm_text_rows
			filled := g_fm_text_rows_filled
			cells := g_fm_text_cells
			fused := ftr_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
			assert g_fm_text_rows - rows == c[1].u64(), '${name} on ${workers}: ${g_fm_text_rows - rows} row tables made, want ${c[1]}'
			assert g_fm_text_rows_filled - filled == c[2].u64(), '${name} on ${workers}: ${g_fm_text_rows_filled - filled} text tables made from a row table, want ${c[2]}'
			if c[3] == 'lazy' {
				assert g_fm_text_cells == cells, '${name} on ${workers}: ${g_fm_text_cells - cells} text cells read for a table no kernel read'
			}
		}
		// the switch: the text table at once, the same bytes, no row table
		g_fm_text_rows_off = true
		g_fused_workers = 4
		rows := g_fm_text_rows
		off := ftr_eval(prog, false)
		g_fm_text_rows_off = false
		assert walk == off, '${name} off: the answer ${off.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fm_text_rows == rows, '${name} off: a row table was made'
	}
}
