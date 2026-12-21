module code

import os

// fused_pres_parts_test.v — cx-core-code#309 piece 139 (pres_parts): a presence map of kept keys in
// row order keeps the workers' key lists unjoined, its dense table filled on the workers.
//
// TPC-H q04's $late — [?to-map [?for [in $l $li] [where [< $l.l_commitdate $l.l_receiptdate]]
// [group-by $l.l_orderkey] [yield ($key, true)]]] — reads each worker's distinct kept keys in row
// order (fs_pres_range), then copied them into one list on the workers (piece 96) and set a byte a
// key of the dense table on the caller (fa_pres_map_of): about 1.4 million keys, 11 MB copied into
// fresh pages — memmove 166 of q04's working samples (box-1 arm64, cx build --native, prof-cea66).
// The query only probes the map ([$present [$map:get $late $o.o_orderkey]]). Now, when the keys'
// span takes a dense table, each worker sets its own keys' bytes and the map's entries are the
// lists joined only when something reads them (FaPresParts); the same keys, in the same order.

fn fpp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,cd,rd,p'
	mut x := u64(309136)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// four lines an order, ascending; two dates of one month each
		sb << '${i / 4 * 3 + 1},1995-03-${r % 28 + 1:02},1995-03-${(r >> 8) % 28 + 1:02},${(r >> 16) % 5}'
	}
	return sb.join('\n') + '\n'
}

fn fpp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_map_keeps_its_parts_and_fills_its_table_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pres-parts-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_pres_parts_off = false
	}
	p := os.join_path(dir, 'l.csv')
	// 400,000 lines: 100,000 orders over seven chunks
	os.write_file(p, fpp_csv(400000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$l [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], cd: \$r.cd, rd: \$r.rd, p: [cast \$r.p :int]}]]]\n' +
		'      [= \$late [?to-map [?for [in \$x \$l] [where [< \$x.cd \$x.rd]] [group-by \$x.ok] [yield (\$key, true)]]]]\n'
	progs := {
		// q04's read: a probe only
		'probe':   head + '  [?to-array [?for [in \$o \$l] [where [= \$o.p 2]] [where [\$present [\$map:get \$late \$o.ok]]] [group-by \$o.p] [yield {p: \$key, n: \$count}]]]]'
		// the entries read: their count, order and ends
		'entries': head + '  [?let [= \$ks [\$map:keys \$late]] [?str "{[\$count \$ks]} {[\$nth \$ks 1]} {[\$nth \$ks 2]} {[\$nth \$ks [\$count \$ks]]} {[\$sum \$ks]} {[\$map:get \$late 4]}"]]]'
	}
	mut parts := u64(0)
	for name, prog in progs {
		walk := fpp_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [2, 4, 7] {
			g_fused_workers = workers
			before := g_fs_pres_parts
			fused := fpp_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			got := g_fs_pres_parts - before
			assert got > 0, '${name} on ${workers}: the presence map joined its keys'
			parts += got
			g_fs_pres_parts_off = true
			b2 := g_fs_pres_parts
			off := fpp_eval(prog, false)
			g_fs_pres_parts_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fs_pres_parts == b2, '${name} on ${workers}: the switch did not hold'
		}
	}
	assert parts > 0
}
