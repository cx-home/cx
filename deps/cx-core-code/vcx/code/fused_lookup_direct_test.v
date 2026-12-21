module code

import os

// fused_lookup_direct_test.v — cx-core-code#309 (the column engine for cx pivots): a lookup column
// of one plain int key field probes its table from the key column's own cells. fl_lookup_vec
// made three arrays a chunk for it — the key column widened to a new i64 array (512 KB at 65,536
// rows), each row's value index (256 KB) and the values (512 KB) — each from the heap's large
// spans under one lock and zero-filled: in 1 ms samples of TPC-H q7 after the scan read its float
// columns in place (cx build --native, box-p arm64, 16 scan workers, cell box-p-cea12) 183 of the
// workers' 255 allocator samples were under fl_lookup_vec (81 of them its key's fl_vec), q5 168 of
// 191. The probe reads the key cells at the column's width a block of rows at a time and writes
// each block's values: one array a chunk (the values; a text lookup's value indexes). The answers
// stay the walker's bytes on 1 and 4 workers: key columns one, two, four and eight bytes wide,
// negative keys, int, float and text values, keys the map does not hold, a default, a lookup read
// by a [where], and a lookup keyed by another lookup (the inner one direct).

fn fld_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fld_csvs(dir string) (string, string) {
	flags := ['A', 'N', 'R']
	mut li := []string{cap: 30001}
	li << 'ok,sk,sn,s4,s8,f,v'
	mut x := u64(309014)
	for i in 0 .. 30000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sk := i64(r[0] % 100)
		li << '${i / 4 + 1},${sk},${sk - 50},${sk * 1000 - 40000},${sk * 100000000 - 5000000000},${flags[r[1] % 3]},${r[2] % 1000}.${r[3] % 100:02}'
	}
	mut su := []string{cap: 101}
	su << 'sk,sn,s4,s8,nk,name,w'
	for s in 0 .. 100 {
		su << '${s},${s - 50},${i64(s) * 1000 - 40000},${i64(s) * 100000000 - 5000000000},${s % 7},name${s % 11:02},${s % 5 + 1}.25'
	}
	pl := os.join_path(dir, 'li.csv')
	ps := os.join_path(dir, 'su.csv')
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	os.write_file(ps, su.join('\n') + '\n') or { panic(err) }
	return pl, ps
}

fn fld_head(pl string, ps string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], sn: [cast \$r.sn :int], s4: [cast \$r.s4 :int], s8: [cast \$r.s8 :int], f: \$r.f, v: [cast \$r.v :float]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n" +
		'      [= \$su [?for [in \$r \$r1] [yield {sk: [cast \$r.sk :int], sn: [cast \$r.sn :int], s4: [cast \$r.s4 :int], s8: [cast \$r.s8 :int], nk: [cast \$r.nk :int], name: \$r.name, w: [cast \$r.w :float]}]]]\n'
}

// q7's shape: int, float and text lookups in the grouped pass, the float one missing some keys;
// the three key columns of different widths, one with negative keys
fn fld_q7(h string) string {
	return h + '      [= \$sup [?for-map [in \$s \$su] [yield-map \$s.sn \$s.nk]]]\n' +
		'      [= \$nm [?for-map [in \$s \$su] [yield-map \$s.s4 \$s.name]]]\n' +
		'      [= \$wt [?for-map [in \$s \$su] [where [< \$s.sk 40]] [yield-map \$s.s8 \$s.w]]]\n' +
		'  [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$wt \$l.s8]]]\n' +
		'      [= \$n [\$map:get \$sup \$l.sn]] [= \$x [* \$l.v [\$map:get \$wt \$l.s8]]]\n' +
		'      [group-by [\$map:get \$nm \$l.s4]] [order-by \$key]\n' +
		'      [yield {k: \$key, sn: [\$sum \$group/n], sx: [\$sum \$group/x], c: \$count}]]]]\n'
}

// a default: a key the map does not hold answers the [?else]'s int
fn fld_else(h string) string {
	return h + '      [= \$sup [?for-map [in \$s \$su] [where [< \$s.sk 60]] [yield-map \$s.s4 \$s.nk]]]\n' +
		'  [?to-array [?for [in \$l \$li]\n' + '      [= \$n [?else [\$map:get \$sup \$l.s4] 0]]\n' +
		'      [group-by \$l.f] [order-by \$key]\n' +
		'      [yield {f: \$key, sn: [\$sum \$group/n], c: \$count}]]]]\n'
}

// a lookup read by a [where], and a lookup keyed by another lookup (q5's shape)
fn fld_nest(h string) string {
	return h + '      [= \$sup [?for-map [in \$s \$su] [yield-map \$s.sk \$s.nk]]]\n' +
		'      [= \$reg [?for-map [in \$s \$su] [where [< \$s.sk 7]] [yield-map \$s.sk \$s.name]]]\n' +
		'      [= \$w8 [?for-map [in \$s \$su] [yield-map \$s.s8 \$s.sk]]]\n' +
		'  [?to-array [?for [in \$l \$li] [where [> [\$map:get \$sup \$l.sk] 1]] [where [< [\$map:get \$w8 \$l.s8] 90]]\n' +
		'      [= \$x \$l.v]\n' +
		'      [group-by [\$map:get \$reg [\$map:get \$sup \$l.sk]]] [order-by \$key]\n' +
		'      [yield {k: \$key, sx: [\$sum \$group/x], c: \$count}]]]]\n'
}

fn test_a_lookup_column_probes_its_table_from_the_key_columns_own_cells() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-direct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	pl, ps := fld_csvs(dir)
	h := fld_head(pl, ps)
	progs := [fld_q7(h), fld_else(h), fld_nest(h)]
	names := ['q7', 'else', 'nest']
	for pi, prog in progs {
		want := fld_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fl_lookup_direct = 0
			got := fld_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			assert g_fl_lookup_direct > 0, '${names[pi]} workers ${w}: no lookup column probed from its key column\'s own cells'
		}
	}
}
