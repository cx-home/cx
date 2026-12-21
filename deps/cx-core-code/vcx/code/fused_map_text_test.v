module code

import os

// fused_map_text_test.v — cx-core-code#163 (TPC-H at SF 1 in cx, interpreted): q18's
//   [= $names [?for-map [in $c $customer] [yield-map $c.c_custkey $c.c_name]]]
// is a lazy map with a lookup table beside it (fm_lookup_of), and c_name is a utf8 column (no
// dictionary: 150,000 distinct texts). The table's text part read a cell (a node) for every row and
// found each text's index in a V map of strings (a key copy, a rehash as it grew): ~23 of q18's
// 95 ms on box-2 (pandas 92.9 ms, 1.02x). The table reads a cell only for a text it has not seen
// (one per distinct text), and the texts' indices — the identity a grouping by the lookup reads
// (FlVec.lids) — answer as before.
//
// The cases: a utf8 column of 12,000 rows holding 11,400 distinct texts read by a grouping through
// the table (11,400 cells, not 12,000), and q18's shape (every text distinct, read by the yield of
// an ordered, limited comprehension), each the walker's answer, each a lazy map. cx-core-code#309
// piece 87 (text_rows): q18's map keeps its keys' rows only and the yield reads its 20 names from
// their rows — no cell read by a table (fused_text_rows_test.v); the grouping's kernel has the
// text table made, one cell per distinct text as before.

fn fmt_csv(rows int, distinct int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,n,i'
	mut x := u64(163018)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i * 2 + 1},Customer#${(i % distinct):09},${r % 977}'
	}
	return sb.join('\n') + '\n'
}

fn fmt_lines(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,q'
	mut x := u64(163019)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 24000 + 1},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn fmt_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_utf8_text_value_table_reads_one_cell_per_distinct_text() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-text-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	pd := os.join_path(dir, 'd.csv')
	pu := os.join_path(dir, 'u.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(pd, fmt_csv(12000, 11400)) or { panic(err) }
	os.write_file(pu, fmt_csv(12000, 12000)) or { panic(err) }
	os.write_file(pl, fmt_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$d0 [\$csv:rows [\$io:open '${pd}' \"r\"]]]\n      [= \$ds [?for [in \$r \$d0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$u0 [\$csv:rows [\$io:open '${pu}' \"r\"]]]\n      [= \$us [?for [in \$r \$u0] [yield {k: [cast \$r.k :int], n: \$r.n, i: [cast \$r.i :int]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	// each case: its program, the cells the table reads, the lazy maps the fused run makes
	cases := {
		// 11,400 distinct texts over 12,000 rows (a utf8 column: a dictionary pays only below ~91 %
		// distinct, the loader's cost rule), a grouping by the lookup's text (its identity)
		'distinct': ['[= \$m [?for-map [in \$o \$ds] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.ok]]] [= \$c \$l.q]
				[group-by [\$map:get \$m \$l.ok]] [order-by \$key] [yield {n: \$key, s: [\$sum \$group/c]}]]]',
			'11400', '1']
		// q18: every text distinct, read by the yield of an ordered, limited comprehension
		'q18':      ['[= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o.n]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 40]] [order-by \$o.i desc \$o.k] [limit 20]
				[yield {n: [\$map:get \$m \$o.k], k: \$o.k}]]]',
			'0', '1']
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			prog := head + '  ' + c[0] + ']'
			walk := fmt_eval(prog, true)
			assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
			cells := g_fm_text_cells
			lazy := g_fm_lazy_maps
			fused := fmt_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
			assert g_fm_lazy_maps - lazy == c[2].u64(), '${name} on ${workers}: ${g_fm_lazy_maps - lazy} lazy maps made, want ${c[2]}'
			assert g_fm_text_cells - cells == c[1].u64(), '${name} on ${workers}: the table read ${g_fm_text_cells - cells} cells, want ${c[1]} (one per distinct text)'
		}
	}
}
