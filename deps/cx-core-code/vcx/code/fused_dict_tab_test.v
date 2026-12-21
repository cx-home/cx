module code

import os

// fused_dict_tab_test.v — cx-core-code#309 (cx pivots TPC-H q14, cx build --native): a [where] that
// compares a text field with a literal,
//
//   [?for [in $r $j] [where [>= $r.d "1995-09-01"]] [where [< $r.d "1995-10-01"]] …]
//
// is judged a row by its dictionary entry's keep (SfCol.tab: every [where] on the field read once
// an entry). Every chunk of a loaded list reads ONE dictionary (columnar.md §4.1), and the keep
// table was made again for each chunk: all of the dictionary's entries compared with every literal
// once a chunk, where the chunk's rows then read one byte each. At SF1 on box-p (cell box-p-cea24,
// core 701dc5b7, 1 ms samples) q14's selection workers spent 15 of their 31 ms making the tables
// (sf_cols_of: 2,526 ship dates against two literals for each of lineitem's 92 chunks), and the
// grouped pass's workers (fl_scan: q21, q07, q05) made them under the heap's lock. A worker makes
// a dictionary's table once for its range of chunks and reads the same one at each later chunk of
// that dictionary (g_sf_tab_reuses). The answers stay the walker's bytes on 1 and 4 workers: a
// selection, a sum, a grouping, a field's and / or / not tree, a lookup map's probe by a text, an
// [or] over two fields, a text column no dictionary holds.

fn fdt_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,t,d,w,u,v'
	mut x := u64(309045)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ']
	for i in 0 .. rows {
		mut q := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			q[j] = x >> 33
		}
		sb << '${i + 1},${q[0] % 50},199${q[1] % 7 + 2}-0${q[2] % 9 + 1}-${q[3] % 19 + 10},${words[q[0] % 10]},u${q[1]}x${i},${q[2] % 1000}.${q[3] % 100:02}'
	}
	return sb.join('\n') + '\n'
}

fn fdt_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fdt_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], t: [cast \$r.t :int], d: \$r.d, w: \$r.w, u: \$r.u, v: [cast \$r.v :float]}]]]\n"
}

const fdt_dates = '[where [>= \$r.d "1995-03-01"]] [where [< \$r.d "1996-02-15"]]'

fn test_a_dictionary_keep_table_is_made_once_a_worker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dict-tab-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sf_tab_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// seven chunks: on four workers three ranges hold two chunks each
	os.write_file(p, fdt_csv(400000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fdt_head(p)
	// each case: the let's body and whether a later chunk must read the table its worker made
	cases := {
		// q14's form: a selection by two comparisons of a date with a literal
		'select': ['[?to-array [?for [in \$r \$o] ${fdt_dates} [where [< \$r.t 1]] [where [< \$r.k 20000]] [yield {k: \$r.k, d: \$r.d, v: \$r.v}]]]', 'reuse']
		// the kept rows counted and an int summed
		'sum':    ['([\$count [?to-array [?for [in \$r \$o] ${fdt_dates} [yield \$r.k]]]], [\$sum [?for [in \$r \$o] ${fdt_dates} [yield \$r.t]]])', 'reuse']
		// a grouping of the kept rows
		'group':  ['[?to-array [?for [in \$r \$o] ${fdt_dates} [= \$t \$r.t] [group-by \$r.w] [order-by \$key] [yield {w: \$key, n: \$count, t: [\$sum \$group/t]}]]]', 'reuse']
		// two dictionary fields, each with its own table
		'two':    ['[?to-array [?for [in \$r \$o] ${fdt_dates} [where [!= \$r.w "ab"]] [where [> \$r.w "B"]] [group-by \$r.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]', 'reuse']
		// one field's and / or / not tree
		'tree':   ['[\$sum [?for [in \$r \$o] [where [or [< \$r.d "1993-02-11"] [and [>= \$r.d "1997-05-12"] [not [= \$r.d "1998-01-10"]]]]] [yield \$r.t]]]', 'any']
		// an [or] over two fields
		'ors':    ['[\$sum [?for [in \$r \$o] [where [or [= \$r.w "abd"] [< \$r.d "1992-03-11"]]] [yield \$r.t]]]', 'any']
		// a lookup map's probe by a text field, then the dates
		'probe':  ['[?let [= \$m [?for-map [in \$x ["ab", "c", "zz"]] [yield-map \$x true]]] [\$sum [?for [in \$r \$o] [where [\$present [\$map:get \$m \$r.w]]] ${fdt_dates} [yield \$r.t]]]]', 'any']
		// a text no dictionary holds beside a dictionary's
		'utf8':   ['[\$sum [?for [in \$r \$o] [where [> \$r.u "u5"]] ${fdt_dates} [yield \$r.t]]]', 'any']
		// no row kept, and every row kept
		'none':   ['([\$count [?to-array [?for [in \$r \$o] [where [> \$r.d "1999-01-01"]] [yield \$r.k]]]], [\$count [?to-array [?for [in \$r \$o] [where [> \$r.d "1990-01-01"]] [where [!= \$r.w "zz"]] [yield \$r.k]]]])', 'any']
	}
	for name, c in cases {
		prog := head + '  ' + c[0] + ']'
		walk := fdt_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_sf_tab_reuses
			fused := fdt_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if c[1] == 'reuse' {
				assert g_sf_tab_reuses > before, '${name} on ${workers}: every chunk made its dictionary\'s keep table again'
			}
		}
		// the switch: a table a chunk, the same bytes
		g_sf_tab_off = true
		g_fused_workers = 4
		before := g_sf_tab_reuses
		fused := fdt_eval(prog, false)
		g_sf_tab_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_sf_tab_reuses == before, '${name} off: a chunk read a table kept from another'
	}
}
