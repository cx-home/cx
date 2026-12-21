module code

import os

// fused_pres_bits_test.v — cx-core-code#273 piece 153 (pres_bits): a [?to-map] of a dense
// grouping whose pairs are ($key, LITERAL) marks one byte a key offset on the workers.
//
// TPC-H q22's
//
//   [= $buyers [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key, true)]]]]
//
// is read only by [where [not [$present [$map:get $buyers $c.c_custkey]]]]: the presence table
// beside the lazy map (fa_pres_to_map) is all a read needs. The dense grouping made every group's
// first row and count and numbered the groups in first-appearance order first (fa_dense_groups_par:
// a min/max pass, the scatter of every row's (offset, row) to its range, the marks, the fill) —
// box-1 arm64 q22 x20 (prof-ce273g, core 892cbe715): fa_dense_scatter_rows 65 + fa_dense_fill 29 +
// fa_dense_scatter_mark 15 + fa_dense_minmax 7 of the query's 215 self samples.
//
// Now each worker marks its chunks' key offsets in one byte table (the presence table itself) and
// the map's entries — its keys in first-appearance order — are walked out of the rows only when a
// read needs them. The same answers, the walker's, on 1, 2, 4 and 7 workers; the switch; shapes
// that are no presence map (a count, a [limit], an [order-by]) as before.

fn fpb_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,lk'
	mut x := u64(273153)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ck: keys scattered over 1..60000, most met many times, some never; lk: runs of four rows
		// a key, ascending, with gaps
		ck := (r % 40000) / 2 * 3 + 1 + r % 2
		lk := i64(i / 4) * 3 + i64((i / 4) % 5)
		sb << '${i + 1},${ck},${lk}'
	}
	return sb.join('\n') + '\n'
}

fn fpb_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_map_of_a_dense_grouping_marks_one_byte_a_key() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pres-bits-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 400,000 rows: eight chunks
	os.write_file(p, fpb_csv(400000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], lk: [cast \$r.lk :int]}]]]\n"
	// the presence maps: read back by key, probed by a kernel (q22's $ans), whole (its entries in
	// first-appearance order), a text literal, keys in runs
	pres := {
		'get':     '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 59998, 59999, 60000, 200000]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'q22':     '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]] [?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$b \$c.lk]]]] [= \$q \$c.ok] [group-by [\$string-length [\$string \$c.lk]]] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
		'whole':   '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]] \$b'
		'text':    '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, "y")]]]] [?to-array [?for [in \$k [0, 1, 2, 4, 59999, 60000]] [yield [\$map:get \$b \$k]]]]'
		'runs':    '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 299999, 300000, 300003]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'runs-whole': '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, true)]]]] \$b'
	}
	// no presence map of the whole grouping: as before
	other := {
		'count':   '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
		'limit':   '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [limit 50] [yield (\$key, true)]]]'
		'ordered': '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [order-by \$key desc] [yield (\$key, true)]]]'
		'array':   '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]'
	}
	mut walks := map[string]string{}
	for name, q in pres {
		walks[name] = fpb_eval(head + '  ' + q + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	for name, q in other {
		walks[name] = fpb_eval(head + '  ' + q + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	for workers in [1, 2, 4, 7] {
		g_fused_workers = workers
		for name, q in pres {
			prog := head + '  ' + q + ']'
			pb := g_fa_pres_bits
			fused := fpb_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert g_fa_pres_bits > pb, '${name} on ${workers}: the presence map was not marked a byte a key'
			// the switch: the dense grouping as before, the same answer
			g_fa_pres_bits_off = true
			pb2 := g_fa_pres_bits
			off := fpb_eval(prog, false)
			g_fa_pres_bits_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fa_pres_bits == pb2, '${name} on ${workers}: the switch did not hold'
		}
		for name, q in other {
			prog := head + '  ' + q + ']'
			pb := g_fa_pres_bits
			fused := fpb_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert g_fa_pres_bits == pb, '${name} on ${workers}: a grouping that is no presence map of every group was marked a byte a key'
		}
	}
}
