module code

import os

// fused_load_dict_test.v — https://github.com/cx-home/cx-core-code/issues/270, design slice 1
// (https://github.com/cx-home/cx-core-code/issues/270#issuecomment-7345603969): a CSV load keeps
// a text column's dictionary.
//
// A load range seals its first piece (fused_load_first_piece, 256 KiB: some 5,000 rows) on its
// own. On it nearly every value of a column like H2O's id3 (100,000 values of 12 bytes drawn at
// random) is new, and the seal's cost rule, judged there, dropped the dictionary for the rest of
// the list: every chunk plain strings, so a group key or join key on the column had no code. The
// rule is judged now once the dictionary has had a full chunk of rows (cx-core-data
// Column.sealed_copy): every chunk of the loaded field reads a dictionary, one dictionary for the
// list (fused_load_one_dict), and the answers stay the walker's bytes on 1, 2 and 4 workers.

fn fld_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id3,v'
	mut x := u64(270001)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << 'id${(r % 100000):010},${(r >> 17) % 100}'
	}
	return sb.join('\n') + '\n'
}

fn fld_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_loaded_text_column_keeps_one_dictionary() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-load-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'g.csv')
	// 300,000 rows of 16 bytes: a range's first piece some 16,000 rows, then full chunks
	os.write_file(p, fld_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {id3: \$r.id3, v: [cast \$r.v :int]}]]]\n  [?to-array [?for [in \$l \$rs] [where [< \$l.v 3]] [= \$w \$l.v] [group-by \$l.id3] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/w], c: \$count}]]]]"
	walk := fld_eval(prog, true)
	assert !walk.starts_with('ERR ') && !walk.contains('CXER'), walk.limit(200)
	for workers in [1, 2, 4] {
		g_fused_workers = workers
		loads := g_fused_load_runs
		n0 := g_fused_load_text_chunks
		m0 := g_fused_load_dict_chunks
		k0 := g_fused_load_dicts
		fused := fld_eval(prog, false)
		assert walk == fused, 'on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fused_load_runs == loads + 1, 'on ${workers}: the load pass did not answer'
		n := g_fused_load_text_chunks - n0
		m := g_fused_load_dict_chunks - m0
		k := g_fused_load_dicts - k0
		assert n >= 4, 'on ${workers}: ${n} text chunks'
		assert m == n, 'on ${workers}: ${m} of ${n} id3 chunks read a dictionary'
		// one range reads its own dictionary, each chunk a view of it as it stood at the seal;
		// several ranges are united onto one (fused_load_one_dict)
		if workers > 1 {
			assert k == 1, 'on ${workers}: the id3 chunks read ${k} dictionaries'
		}
	}
}
