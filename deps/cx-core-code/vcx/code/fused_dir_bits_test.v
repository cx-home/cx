module code

import os

// fused_dir_bits_test.v — cx-core-code#309 piece 97 (dir_bits; TPC-H q21's $supps and $lates, cx
// build --native): the table a [?to-map] of a grouping by an int key keeps beside its map
// (fa_int_to_map) was, for keys that lie close together, one int cell a key VALUE in [min, max] —
// 24 MB for q21's order keys 1 .. 6,000,000, zero-filled on the caller's thread and then written
// on the workers, twice a query: in a profile of q21 x20 (cell box-1-cea43, cx build --native, box-1
// arm64) fa_int_to_map read 93 of the caller's 775 samples, 52 of them the fill of zeros. When the
// groups stay in their own order and the key arrives in order — the keys ascending and distinct —
// a key's value index is its rank among the keys, so the table is one BIT a key value and, a word
// of 64 key values, the rank of the word's first key (fa_dir_bits_of: ~1.1 MB for q21's keys,
// written on the workers, the ranges cut at word boundaries); a reader tests the key's bit and
// counts the bits below it (fl_dbits_at). g_fa_dir_bits counts the maps made so.
// g_fa_dir_bits_off (CX_FUSED_DIR_BITS=0): a cell a key value, as before. Every answer the
// walker's on 1, 2, 4, 5 and 16 workers, on and off: keys read back one at a time (present, in a
// gap, below the least, above the greatest), by a later comprehension's [$map:get] column, by a
// [$present] probe, and the map's own keys and values.

fn fdb_eval(prog string, walker bool) string {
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
fn fdb_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,bk,sk,n,q,rd,cd'
	mut x := u64(309097)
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

fn fdb_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bk: [cast \$r.bk :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

fn test_a_run_grouping_map_keeps_a_bit_a_key_value() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dir-bits-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_dir_bits_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := fdb_head(fdb_csv(dir))
	m := '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n'
	ml := '      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n'
	// [0] the program; [1] 'bits': the map's table is a bit a key value
	cases := {
		// keys read back one at a time: the first, a gap, below the least, above the greatest
		'get':     [
			h + m +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899], [\$present [\$map:get \$m -901]], [\$present [\$map:get \$m 999999]], [\$present [\$map:get \$m -5000000000]],\n' +
				'   [?to-array [?for [in \$k [\$range -905 -700]] [yield [?else [\$map:get \$m \$k] 0]]]])]\n',
			'bits']
		// q21's $ans: a later comprehension reads the map as a column, in its [where]s and its yield
		'column':  [
			h + m +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.q 40]] [where [> [\$map:get \$m \$l.ok] 2]] [= \$d [\$map:get \$m \$l.ok]] [group-by \$d] [order-by \$key] [yield {d: \$key, n: \$count}]]]]\n',
			'bits']
		// the filtered grouping's map (its keys: the kept rows' alone), read by a [$present] probe
		'present': [
			h + ml +
				'  ([\$count [\$map:keys \$m]], [\$count [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$m \$l.ok]]] [yield \$l.ok]]]],\n' +
				'   [\$count [?to-array [?for [in \$l \$li] [where [not [\$present [\$map:get \$m \$l.ok]]]] [yield \$l.ok]]]],\n' +
				'   [\$sum [?to-array [?for [in \$l \$li] [where [= [\$map:get \$m \$l.ok] 1]] [yield \$l.q]]]])]\n',
			'bits']
		// an eight-byte key far apart: no table by key value (hashed, as before)
		'far':     [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.bk] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -3600000006300], [\$present [\$map:get \$m 7]])]\n',
			'']
		// an [order-by] after the grouping: the groups not in their own order (a cell a key value)
		'ordered': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [order-by \$count desc \$key] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$present [\$map:get \$m -901]])]\n',
			'']
	}
	for name, c in cases {
		prog := c[0]
		want := fdb_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_dir_bits_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fa_dir_bits
				got := fdb_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
				if !off && w > 1 && c[1] == 'bits' {
					assert g_fa_dir_bits > before, '${name} workers ${w}: the table was a cell a key value'
				}
				if off || c[1] == '' {
					assert g_fa_dir_bits == before, '${name} workers ${w} off ${off}: the table was a bit a key value'
				}
			}
		}
	}
}

// the table itself: every key value of a span read through fl_dbits_at, fl_lookup_find and
// fl_lookup_lane answers the key's place among the keys, or -1 — words with no key, a key at each
// end of a word, a first word that starts mid-range, ranges cut at word boundaries
fn test_a_bit_table_answers_each_key_its_rank() {
	defer {
		g_fused_workers = 0
	}
	for n in [1, 2, 63, 64, 65, 1000, 70000, 200000] {
		for step in [1, 2, 3, 7, 64, 65, 129] {
			mut keys := []i64{cap: n}
			mut x := u64(97 + n + step)
			mut k := i64(-777)
			for _ in 0 .. n {
				x = x * 6364136223846793005 + 1442695040888963407
				k += 1 + i64((x >> 33) % u64(step))
				keys << k
			}
			vals := []i64{len: n, init: index * 3}
			for w in [1, 3, 16] {
				g_fused_workers = w
				lk := fa_dir_bits_of(keys, keys[0], keys[n - 1], vals) or {
					assert false, 'n ${n} step ${step} workers ${w}: no table'
					return
				}
				mut at := 0
				mut probe := []i64{}
				for v := keys[0] - 70; v <= keys[n - 1] + 70; v++ {
					for at < n && keys[at] < v {
						at++
					}
					want := if at < n && keys[at] == v { at } else { -1 }
					got := fl_lookup_find(lk, [v])
					assert got == want, 'n ${n} step ${step} workers ${w}: key ${v} found at ${got}, want ${want}'
					probe << v
					if n > 1000 && v > keys[0] + 5000 && v < keys[n - 1] - 5000 {
						// the long spans: the two ends and a stride between them
						v += 997
					}
				}
				mut pid := []int{len: probe.len}
				fl_lookup_lane(lk, unsafe { &i64(probe.data) }, probe.len, unsafe { &int(pid.data) })
				for j, v in probe {
					assert pid[j] == fl_lookup_find(lk, [v]), 'n ${n} step ${step} workers ${w}: the lane read key ${v} at ${pid[j]}'
				}
			}
		}
	}
	// a key out of order, a key twice: no table (the eager path decides)
	g_fused_workers = 1
	if _ := fa_dir_bits_of([i64(1), 3, 2, 9], 1, 9, [i64(0), 0, 0, 0]) {
		assert false, 'a key out of order made a table'
	}
	if _ := fa_dir_bits_of([i64(1), 3, 3, 9], 1, 9, [i64(0), 0, 0, 0]) {
		assert false, 'a key twice made a table'
	}
}
