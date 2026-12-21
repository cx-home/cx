module code

import os

// fused_slice_dict_test.v — cx-core-code#309 piece 114 (slice_dict; TPC-H q09's $oyear, cx build
// --native): a text slice of a dictionary field,
//
//   [= $oyear [?for-map [in $o $orders] [yield-map $o.o_orderkey [$str:slice $o.o_orderdate 1 4]]]]
//
// was made a chunk at a time (fl_slice_vec): the field's vector with a node for every dictionary
// entry (fl_vec), then every entry sliced and numbered through a map of the slices — for each of
// the list's chunks, though they share one dictionary. In a profile of q09 x20 (box-1-cea50,
// column-engine-a/next-r52, cx build --native, box-1 arm64) fl_vec read 514 of fm_par_vals' 660
// samples on the workers, and the caller waited on them 73 of its 491. The dictionary's slices are
// now made once, when the slice is planned, if every chunk of the list holds the field as one
// dictionary with no null or absent cell; a chunk then reads each row's entry's slice index
// (g_fl_slice_dict counts the chunks read so). g_fl_slice_dict_off (CX_FUSED_SLICE_DICT=0): a
// chunk at a time, as before. Every answer the walker's on 1 and 4 workers, on and off: a map's
// value (q09's), a group key (q07's), two slices of one field, a field with an absent cell.

// 40,000 rows: `k` 0 .. 39,999, `d` one of 300 dates 'YYYY-MM-DD', `e` the same but absent from
// one row in 997 (an empty cell), `n` 0 .. 90
fn fsd_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,d,e,n'
	mut x := u64(309114)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		day := int(r % 300)
		d := '${1992 + day % 7}-${(day % 12 + 1):02}-${(day % 28 + 1):02}'
		e := if i % 997 == 5 { '' } else { d }
		sb << '${(i64(i) * 7919) % rows},${d},${e},${(r >> 9) % 91}'
	}
	return sb.join('\n') + '\n'
}

fn fsd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_dictionary_fields_slices_are_made_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-slice-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_slice_dict_off = false
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fsd_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], d: \$r.d, e: \$r.e, n: [cast \$r.n :int]}]]]\n"
	progs := {
		'map':   ['[= \$yr [?for-map [in \$o \$rs] [yield-map \$o.k [\$str:slice \$o.d 1 4]]]]\n  [?to-array [?for [in \$l \$rs] [where [< \$l.n 30]] [= \$w \$l.n] [group-by [\$map:get \$yr \$l.k]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w]}]]]', 'dict']
		'key':   ['[?to-array [?for [in \$l \$rs] [= \$w \$l.n] [group-by [\$str:slice \$l.d 1 7]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w], c: \$count}]]]', '']
		'two':   ['[= \$ym [?for-map [in \$o \$rs] [yield-map \$o.k [\$str:slice \$o.d 6 7]]]]\n  [= \$yr [?for-map [in \$o \$rs] [yield-map \$o.k [\$str:slice \$o.d 1 4]]]]\n  [?to-array [?for [in \$l \$rs] [where [> \$l.n 50]] [= \$w \$l.n] [group-by ([\$map:get \$yr \$l.k], [\$map:get \$ym \$l.k])] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w]}]]]', 'dict']
		'blank': ['[= \$yr [?for-map [in \$o \$rs] [yield-map \$o.k [\$str:slice \$o.e 1 4]]]]\n  [?to-array [?for [in \$l \$rs] [where [< \$l.n 30]] [= \$w \$l.n] [group-by [\$map:get \$yr \$l.k]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/w]}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fsd_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fl_slice_dict_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fl_slice_dict
				fused := fsd_eval(prog, false)
				assert walk == fused, '${name} on ${workers} slice_dict off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off {
					assert g_fl_slice_dict == before, '${name} on ${workers}: off, yet a chunk read the dictionary\'s slices'
				} else if q[1] == 'dict' {
					assert g_fl_slice_dict > before, '${name} on ${workers}: no chunk read the dictionary\'s slices'
				}
			}
		}
	}
}
