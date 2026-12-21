module code

import os

// fused_rec_field_rows_test.v — cx-core-code#309 piece 107 (rec_field_rows; TPC-H q02's yield,
// cx build --native): a record yield's text field of a record map ([= $s [$map:get $sup
// $x.ps_suppkey]] … s_address: $s.s_address) was planned as a kernel column (fl_lookup_of), so
// the map's field table was made (fm_rec_make: every kept row's text, a map of the distinct
// texts) for each of the yield's text fields — q02's s_name, s_address, s_phone, s_comment over
// the ~2,000 European suppliers and p_mfgr over the brass parts, for the 100 rows its [limit]
// keeps: fm_rec_make 15 of the caller's 63 samples (q02 x20, cell box-1-cea48, box-1 arm64). Such a
// field is now read from the map's rows for the kept rows while they are at most one in four of
// the map's rows (fs_rfrow_of / fs_rec_frow_col: each key's row, that row's text cell); more, and
// the field's table is made and read, as before. g_fs_rec_frows counts such columns;
// g_fs_rec_frow_off (CX_FUSED_REC_FIELD_ROWS=0): the kernel column, as before. Every answer the
// walker's on 1 and 4 workers, on and off.

// `rows` records: k = 2i + 1, n a unique text, d one of 7 texts, i 0 .. 976
fn ffr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,n,d,i'
	mut x := u64(309107)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i * 2 + 1},Supplier#${i:09} ${r % 1000},Manufacturer#${r % 7},${r % 977}'
	}
	return sb.join('\n') + '\n'
}

fn ffr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_record_yield_reads_a_record_maps_text_field_from_its_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rec-field-rows-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_rec_frow_off = false
	}
	pu := os.join_path(dir, 'u.csv')
	os.write_file(pu, ffr_csv(12000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$u0 [\$csv:rows [\$io:open '${pu}' \"r\"]]]\n      [= \$us [?for [in \$r \$u0] [yield {k: [cast \$r.k :int], n: \$r.n, d: \$r.d, i: [cast \$r.i :int]}]]]\n      [= \$m [?for-map [in \$o \$us] [yield-map \$o.k \$o]]]\n"
	// [1] 'rows': the yield's text fields read from the map's rows
	cases := {
		'q02':  ['[?to-array [?for [in \$o \$us] [where [< \$o.i 3]] [= \$s [\$map:get \$m \$o.k]]
				[yield {k: \$o.k, n: \$s.n, d: \$s.d, i: \$o.i}]]]',
			'rows']
		'few':  ['[?to-array [?for [in \$o \$us] [where [< \$o.i 40]] [= \$s [\$map:get \$m \$o.k]] [order-by \$o.i desc \$o.k] [limit 20]
				[yield {n: \$s.n, k: \$o.k}]]]',
			'']
		'all':  ['[\$count [?to-array [?for [in \$o \$us] [where [>= \$o.i 0]] [= \$s [\$map:get \$m \$o.k]] [yield {k: \$o.k, n: \$s.n}]]]]',
			'']
		'int':  ['[?to-array [?for [in \$o \$us] [where [< \$o.i 3]] [= \$s [\$map:get \$m \$o.k]] [yield {k: \$o.k, i: \$s.i}]]]',
			'']
		'miss': ['[= \$h [?for-map [in \$o \$us] [where [< \$o.i 500]] [yield-map \$o.k \$o]]]
			[?to-array [?for [in \$o \$us] [where [< \$o.i 3]] [= \$s [\$map:get \$h \$o.k]] [yield {k: \$o.k, n: [?else \$s.n "-"]}]]]',
			'']
	}
	for name, c in cases {
		prog := head + '      ' + c[0] + ']'
		walk := ffr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fs_rec_frow_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fs_rec_frows
				fused := ffr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
				if off {
					assert g_fs_rec_frows == before, '${name} on ${workers} off: the yield read the map\'s rows'
				} else if c[1] == 'rows' {
					assert g_fs_rec_frows > before, '${name} on ${workers}: the yield made the field\'s table'
				}
			}
		}
	}
}
