module code

import os

// fused_lkcmp_kept_test.v — cx-core-code#309 piece 98 (lkcmp_kept; TPC-H q02's $ans, cx build
// --native): a [where] comparing a float-valued lookup with a float field or a number,
//
//   [where [= $x.ps_supplycost [$map:get $least $x.ps_partkey]]]
//
// read its map once into a table of its own when the [where] was planned (sf_lkcmp_of): every
// entry of the map — for a grouping's lazy [?to-map] that made each entry and the map's index
// first (FaKVF.lazy_entries, cx.map_keyed_entries), though the grouping had kept a table of the
// map's keys and float values beside it (fa_flt_to_map, fl_pre_put). In a profile of q02 x20
// (cell box-1-cea43, cx build --native, box-1 arm64) sf_lkcmp_of read 87 of the caller's 172
// samples. The comparison now reads the kept table itself when it holds every key of the map
// with a float value (FlLookup.full, .flt): no entry made, no second table
// (g_sf_lkcmp_kept counts the comparisons planned so). g_sf_lkcmp_kept_off
// (CX_FUSED_LKCMP_KEPT=0): the entries read into a table, as before. Every answer the walker's on
// 1, 4 and 5 workers, on and off: keys close together (a table by key value) and far apart (a
// hashed table), the lookup on either side, a field, a literal and a bound number beside it, a
// key the map does not hold (the walker's answer).

fn flk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 200,000 rows: `pk` 1 .. 20,000 in no order, `fk` = pk x 1,000,003 (far apart), `c` a cost of two
// decimals, `g` 0 or 1 (half the rows), `q` 1 .. 50
fn flk_csv(dir string) string {
	mut sb := []string{cap: 200001}
	sb << 'pk,fk,c,g,q'
	mut x := u64(309098)
	for _ in 0 .. 200000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		pk := i64(r[0] % 20000) + 1
		sb << '${pk},${pk * 1000003},${r[1] % 900 + 100}.${r[2] % 90 + 10},${r[2] % 2},${r[1] % 50 + 1}'
	}
	p := os.join_path(dir, 'ps.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn test_a_lookup_comparison_reads_the_table_kept_beside_a_grouping_map() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lkcmp-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sf_lkcmp_kept_off = false
	}
	caps_set_all()
	effects_trace_disable()
	p := flk_csv(dir)
	h := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$ps [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], fk: [cast \$r.fk :int], c: [cast \$r.c :float], g: [cast \$r.g :int], q: [cast \$r.q :int]}]]]\n'
	least := '      [= \$least [?to-map [?for [in \$x \$ps] [= \$c \$x.c] [group-by \$x.pk] [yield (\$key, [\$min \$group/c])]]]]\n'
	// [0] the program; [1] 'kept': the comparison reads the grouping's kept table
	cases := {
		// q02: the rows whose cost is their key's least (keys close together: a table by key value)
		'q02':   [
			h + least +
				'  [?to-array [?for [in \$x \$ps] [where [= \$x.c [\$map:get \$least \$x.pk]]] [order-by \$x.pk \$x.q] [limit 300] [yield {pk: \$x.pk, c: \$x.c, q: \$x.q}]]]]\n',
			'kept']
		// the lookup first, keys far apart (a hashed table), a sum
		'far':   [
			h +
				'      [= \$tot [?to-map [?for [in \$x \$ps] [= \$c \$x.c] [group-by \$x.fk] [yield (\$key, [\$sum \$group/c])]]]]\n' +
				'  [\$count [?to-array [?for [in \$x \$ps] [where [> [\$map:get \$tot \$x.fk] [* 10.0e0 \$x.c]]] [yield \$x.q]]]]]\n',
			'']
		'farf':  [
			h +
				'      [= \$mx [?to-map [?for [in \$x \$ps] [= \$c \$x.c] [group-by \$x.fk] [yield (\$key, [\$max \$group/c])]]]]\n' +
				'  ([\$count [?to-array [?for [in \$x \$ps] [where [= [\$map:get \$mx \$x.fk] \$x.c]] [yield \$x.q]]]], [\$count [?to-array [?for [in \$x \$ps] [where [< \$x.c [\$map:get \$mx \$x.fk]]] [yield \$x.q]]]])]\n',
			'kept']
		// q15: a literal and a bound number beside the lookup
		'lit':   [
			h + least +
				'      [= \$top 150.5e0]\n' +
				'  ([\$count [?to-array [?for [in \$x \$ps] [where [< [\$map:get \$least \$x.pk] 120.0e0]] [yield \$x.q]]]], [\$count [?to-array [?for [in \$x \$ps] [where [>= [\$map:get \$least \$x.pk] \$top]] [yield \$x.q]]]])]\n',
			'kept']
		// a map of half the rows' keys: a row whose key it does not hold is the walker's to answer
		'miss':  [
			h +
				'      [= \$half [?to-map [?for [in \$x \$ps] [where [= \$x.g 1]] [where [< \$x.pk 9000]] [= \$c \$x.c] [group-by \$x.pk] [yield (\$key, [\$min \$group/c])]]]]\n' +
				'  [?to-array [?for [in \$x \$ps] [where [< \$x.pk 9000]] [where [= \$x.c [?else [\$map:get \$half \$x.pk] 0.0e0]]] [order-by \$x.pk \$x.q] [limit 50] [yield {pk: \$x.pk, c: \$x.c}]]]]\n',
			'']
	}
	for name, c in cases {
		prog := c[0]
		want := flk_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_sf_lkcmp_kept_off = off
			for w in [1, 4, 5] {
				g_fused_workers = w
				before := g_sf_lkcmp_kept
				got := flk_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
				if !off && w > 1 && c[1] == 'kept' {
					assert g_sf_lkcmp_kept > before, '${name} workers ${w}: the map\'s entries were read into a table'
				}
				if off {
					assert g_sf_lkcmp_kept == before, '${name} workers ${w} off: the comparison read the kept table'
				}
			}
		}
	}
}
