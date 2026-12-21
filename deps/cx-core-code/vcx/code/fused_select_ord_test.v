module code

import os

// fused_select_ord_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a fused selection's
// [order-by] key whose every value is an int, or every value a float, is compared as an int or a
// float (sort_num_cmp's own arms), not through node_compare per comparison — each answer
// as the walker's, ties kept in row order in both directions.
//
// TPC-H q11 orders its ~1 000 kept parts by a float value, desc: the sort was 65 % of that
// selection's samples (fs_keyed_lt -> node_compare); q11 1.06x pandas at SF1 on box-1. A key mixing
// ints and floats, or holding a text, keeps node_compare.

fn fso_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,f,i,t'
	mut x := u64(272110)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		f := match r % 13 {
			0 { '0.0' }
			1 { '-0.0' }
			2 { '7.5' }
			else { '${i64(r % 2000) - 1000}.${r % 100}' }
		}
		sb << '${i},${f},${i64(r % 41) - 20},t${r % 17}'
	}
	return sb.join('\n') + '\n'
}

fn fso_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fso_head(path string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], f: [cast \$r.f :float], i: [cast \$r.i :int], t: \$r.t}]]]\n"
}

fn test_a_fused_selection_orders_an_int_or_float_key_by_its_numbers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-ord-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fso_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := {
		// q11: a float key desc over the kept rows (signed zeros, ties)
		'float-desc': '[?to-array [?for [in \$x \$rs] [where [> \$x.i -5]] [order-by \$x.f desc] [yield \$x]]]'
		// an int key with ties, then a float key
		'int-float':  '[?to-array [?for [in \$x \$rs] [where [< \$x.k 9000]] [order-by \$x.i \$x.f desc] [yield {k: \$x.k, i: \$x.i}]]]'
		// an int key desc with a limit
		'int-limit':  '[?to-array [?for [in \$x \$rs] [where [> \$x.k 100]] [order-by \$x.i desc] [limit 50] [yield \$x.k]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := fso_head(p) + '  ' + q + ']'
			walk := fso_eval(prog, true)
			runs := g_fused_select_runs
			before := g_fs_ord_typed_keys
			fused := fso_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('[err '), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_select_runs > runs, '${name} on ${workers}: the selection was not answered on the columns'
			assert g_fs_ord_typed_keys > before, '${name} on ${workers}: no [order-by] key was compared as numbers'
		}
	}
}

fn test_a_key_of_mixed_kinds_keeps_node_compare() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-ord-mixed-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fso_csv(8000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := {
		'text':  '[?to-array [?for [in \$x \$rs] [where [> \$x.i 0]] [order-by \$x.t \$x.k desc] [yield \$x.k]]]'
		'mixed': '[= \$ms [?for [in \$x \$rs] [yield {k: \$x.k, m: [?if [< \$x.i 0] [then \$x.i] [else \$x.f]]}]]]
			[?to-array [?for [in \$x \$ms] [where [> \$x.k 10]] [order-by \$x.m] [yield \$x.k]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := fso_head(p) + '  ' + q + ']'
			walk := fso_eval(prog, true)
			fused := fso_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('[err '), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		}
	}
}
