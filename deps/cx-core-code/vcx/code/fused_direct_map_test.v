module code

import os

// fused_direct_map_test.v — cx-core-code#309 (the column engine for cx pivots): the lookup table
// kept beside a [?to-map] of a grouping by one int key (fa_int_to_map) is indexed by the key
// itself when the keys lie close together. TPC-H q21's $supps and $lates map 1.5 million order
// keys of the range 1 .. 6,000,000 to a count: each was hashed into a table of 4 million slots a
// key at a time on the caller's thread (fa_int_to_map: 40 of the caller's 112 serial query ms,
// cell box-p-cea16, cx build --native, box-p arm64), and every later read hashed its key and met a
// slot past the cache. A table of one slot a key value in [min, max] is written and read with no
// hash; keys met in order are met in the table's order.
//
// The answers stay the walker's bytes on 1 and 4 workers: keys in order and shuffled, negative
// keys, reads of keys below, above and between the map's keys (a [where] on the read, a
// [$present], an [?else] default, a sum of the values read); keys far apart keep the hashed table.
//
// Piece 71 (dir_span): keys about five key values apart take the direct table too — fa_direct_map_span
// 4 -> 6. q21's $lates (the orders with a late line: ~1.4 million keys of 1 .. 6,000,000, a span of
// 4.2 keys a key) missed the bound of 4 and was hashed into 4 million slots (12 bytes each, 48 MB) on
// the caller's thread — fa_int_to_map's hashed insert, 4 of the caller's ~45 query samples (cell
// box-p-cea32, cx build --native, box-p, sym31/q21) — while a cell a key value takes 4 bytes: at 6
// key values a key the direct table is 24 bytes a key, the hashed table's least (two slots a key).

fn fdm_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 120,000 rows: `a` in order from -3000 (runs of 1 to 7 rows, a step of 1 to 3 between keys), `s`
// the same keys shuffled by row, `w` the keys far apart (a times 100,003), `f` the keys about five
// key values apart (a times 5, halved: a span of ~5 key values a key), `p` a key to read with:
// one of the map's, one between them, or one far below or above; `v` a small int
fn fdm_csv(dir string) string {
	mut sb := []string{cap: 120001}
	sb << 'a,s,w,f,p,v'
	mut x := u64(309017)
	mut key := i64(-3000)
	mut left := 2
	mut ks := []i64{cap: 120000}
	for _ in 0 .. 120000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		if left == 0 {
			key += i64(r % 3) + 1
			left = int((r >> 8) % 7) + 1
		}
		left--
		ks << key
	}
	for i in 0 .. 120000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		j := int(r % 120000)
		p := match int((r >> 20) % 8) {
			0 { i64(-9000000000) - i64(r % 5) }
			1 { i64(9000000000) + i64(r % 5) }
			2 { ks[0] - 1 - i64(r % 3) }
			3 { key + 1 + i64(r % 3) }
			else { ks[j] + i64((r >> 24) % 2) }
		}
		sb << '${ks[i]},${ks[j]},${ks[i] * 100003},${ks[i] * 5 / 2},${p},${r % 9}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	return path
}

fn fdm_prog(p string, key string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], s: [cast \$r.s :int], w: [cast \$r.w :int], f: [cast \$r.f :int], p: [cast \$r.p :int], v: [cast \$r.v :int]}]]]\n' +
		'      [= \$m [?to-map [?for [in \$l \$li] [= \$v \$l.v] [group-by \$l.${key}] [yield (\$key, [\$count [\$distinct \$group/v]])]]]]\n' +
		// q21's reads: a [where] on the value read by the grouping's own key, the rows counted by it
		'      [= \$big [?to-array [?for [in \$l \$li] [where [> [\$map:get \$m \$l.${key}] 3]] [= \$v \$l.v] [group-by \$l.v] [order-by \$key] [yield {v: \$key, c: \$count, s: [\$sum \$group/v]}]]]]\n' +
		// reads by another key: held, between, below, above
		'      [= \$hit [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.p]]] [= \$n [\$map:get \$m \$l.p]] [group-by \$l.v] [order-by \$key] [yield {v: \$key, c: \$count, n: [\$sum \$group/n]}]]]]\n' +
		'      [= \$dfl [?to-array [?for [in \$l \$li] [= \$n [?else [\$map:get \$m \$l.p] 0]] [group-by \$l.v] [order-by \$key] [yield {v: \$key, n: [\$sum \$group/n]}]]]]\n' +
		'  (\$big, \$hit, \$dfl, [\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -3000], [\$present [\$map:get \$m 123456789]])]\n'
}

fn test_a_to_map_of_close_int_keys_keeps_a_table_indexed_by_the_key() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-direct-map-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fdm_csv(dir)
	keys := ['a', 's', 'w', 'f']
	names := ['in-order', 'shuffled', 'far-apart', 'five-apart']
	for pi, key in keys {
		prog := fdm_prog(p, key)
		want := fdm_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			g_fa_direct_maps = 0
			maps0 := g_fa_map_runs
			got := fdm_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fa_map_runs > maps0, '${names[pi]} workers ${w}: the [?to-map] kept no table beside its map'
			if pi != 2 {
				assert g_fa_direct_maps > 0, '${names[pi]} workers ${w}: the table of close int keys was hashed'
			} else {
				assert g_fa_direct_maps == 0, '${names[pi]} workers ${w}: keys far apart were given a slot a key value'
			}
		}
	}
}
