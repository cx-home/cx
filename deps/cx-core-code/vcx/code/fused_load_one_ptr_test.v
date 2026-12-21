module code

import os

// fused_load_one_ptr_test.v — cx-core-code#309 piece 124 (load_one_ptr): every chunk of a loaded
// list reads its text field through one dictionary.
//
// A CSV file read on several cores is loaded a byte range a thread, each range's text field
// through its own dictionary; fused_load_one_dict then unites them (cx.dict_union: the first
// range's entries first, in order) and re-indexes every range but the first onto the union —
// the first range's chunks kept reading their own dictionary, a prefix of the union. A plan that
// keeps a dictionary's work from the list's first chunk (piece 114's slices, fl_slice_memo; a
// comparison's keys and ranks, fcr_fill) then met two dictionaries: the first range's chunks took
// it, every later range's chunk made it again or walked. TPC-H q09 x20 on box-1 (arm64, cx build
// --native of column-engine-a/lane-cols-r56 f909600e,
// STREAMS/state/measure/bin/column-engine-a/prof-cea67/q09.s1.sample.txt): fl_slice_vec still 27
// of the caller's samples under fm_par_vals, the slices made a chunk at a time.
//
// Now the first range is re-indexed onto the union too (its map the union's own first entries):
// one dictionary for every chunk. The answers stay the walker's bytes on 1, 2 and 4 workers, a
// map of a date's slice (q09's) and a group key of one, and with four load ranges every chunk
// reads the slices made once (g_fl_slice_dict); g_fused_load_one_ptr counts the lists loaded so,
// and with the switch g_fused_load_one_ptr_off the first range keeps its own dictionary, as
// before — the same answers.

fn flo_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,d,n'
	mut x := u64(309124)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		day := int(r % 2400)
		d := '${1992 + day % 7}-${(day % 12 + 1):02}-${(day % 28 + 1):02}'
		sb << '${(i64(i) * 7919) % rows},${d},${(r >> 9) % 91}'
	}
	return sb.join('\n') + '\n'
}

fn flo_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_every_chunk_of_a_loaded_list_reads_one_dictionary() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-load-one-ptr-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fused_load_one_ptr_off = false
	}
	p := os.join_path(dir, 'r.csv')
	// 200,000 rows: on four workers four load ranges, a chunk or more each
	os.write_file(p, flo_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], d: \$r.d, n: [cast \$r.n :int]}]]]\n"
	progs := {
		'map': '[= \$yr [?for-map [in \$o \$rs] [yield-map \$o.k [\$str:slice \$o.d 1 4]]]]\n  [?to-array [?for [in \$l \$rs] [where [< \$l.n 30]] [= \$w \$l.n] [group-by [\$map:get \$yr \$l.k]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w]}]]]'
		'key': '[?to-array [?for [in \$l \$rs] [where [< \$l.d "1995-06-17"]] [= \$w \$l.n] [group-by [\$str:slice \$l.d 1 7]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w], c: \$count}]]]'
	}
	for name, q in progs {
		prog := head + '  ' + q + ']'
		walk := flo_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fused_load_one_ptr_off = off
			for workers in [1, 2, 4] {
				g_fused_workers = workers
				loads := g_fused_load_one_ptr
				slices := g_fl_slice_dict
				fused := flo_eval(prog, false)
				assert walk == fused, '${name} on ${workers} one_ptr off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off {
					assert g_fused_load_one_ptr == loads, '${name} on ${workers}: off, yet a list was loaded onto one dictionary'
				} else if workers > 1 {
					assert g_fused_load_one_ptr > loads, '${name} on ${workers}: the list was not loaded onto one dictionary'
				}
				if name == 'map' && !off && workers == 4 {
					// the map's pass reads every chunk of the four ranges through the slices made once
					assert g_fl_slice_dict - slices >= 4, 'map on 4: ${g_fl_slice_dict - slices} chunks read the dictionary\'s slices'
				}
			}
		}
	}
}
