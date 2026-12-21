module code

import os

// fused_pres_direct_test.v — cx-core-code#309 piece 96 (pres_direct; TPC-H q04's $late, cx build
// --native): the presence map of a filtered grouping's kept keys in order (fl_pres_kept) read each
// range's distinct kept keys with an append a key (fs_pres_range: `keys << v`, the array grown by
// doubling) and joined the ranges' keys on the caller's thread, a copy of every key onto fresh
// memory: in a profile of q04 x20 (cell box-1-cea43, cx build --native, box-1 arm64) array_push read
// 275 and its copies 99 of the workers' ~1,000 samples, and the join 28 of the caller's 170. A
// range now makes room for a chunk's kept rows (and for its rest at the rate met so far) and
// writes its keys in place, the length set once a chunk (g_fs_pres_direct counts the ranges);
// the ranges' keys are joined on the workers, a range a worker, into an array that is not
// zero-filled (g_fs_pres_joined counts the joins of fs_pres_join_min keys or more).
// g_fs_pres_direct_off (CX_FUSED_PRES_DIRECT=0): appended and joined on the caller, as before.
// Every answer the walker's on 1, 2, 4, 5 and 16 workers, on and off.

fn fpd_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,rk,st,c,r'
	mut x := u64(309096)
	mut ok := i64(-300)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// runs of one to seven rows, gaps of one to four between keys
		if i == 0 || r[0] % 4 == 0 {
			ok += i64(r[1] % 4) + 1
		}
		st := if r[2] % 3 == 0 { 'F' } else { 'O' }
		sb << '${ok},${r[3] % 50000},${st},199${r[1] % 7 + 2}-${r[2] % 12 + 1:02}-${r[3] % 28 + 1:02},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[0] % 28 + 1:02}'
	}
	return sb.join('\n') + '\n'
}

fn fpd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_map_of_kept_keys_writes_its_keys_in_place() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pres-direct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 139 (pres_parts) keeps a dense map's ranges unjoined: this test reads piece 96's join
	g_fs_pres_parts_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_pres_direct_off = false
		g_fs_pres_parts_off = false
	}
	p := os.join_path(dir, 'li.csv')
	// five chunks
	os.write_file(p, fpd_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	h := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], rk: [cast \$r.rk :int], st: \$r.st, c: \$r.c, r: \$r.r}]]]\n'
	back := '  ([\$count \$m], [?to-array [?for [in \$k [\$range -310 [+ -300 190000]]] [where [\$present [\$map:get \$m \$k]]] [yield \$k]]], [?to-array [?for [in \$e [\$map:keys \$m]] [where [< \$e -200]] [yield \$e]]])]\n'
	// [0] the program, [1] 'join': fs_pres_join_min kept keys or more (joined on the workers)
	progs := {
		// q04: a comparison of two date texts (about half the rows kept)
		'q04':  [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.c \$l.r]] [group-by \$l.ok] [yield (\$key, true)]]]]\n' + back, 'join']
		// a text [where] that keeps a row in three
		'eq':   [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [= \$l.st "F"]] [group-by \$l.ok] [yield (\$key, 1)]]]]\n' + back, '']
		// a [where] and a comparison, a text literal
		'both': [h + '      [= \$m [?to-map [?for [in \$l \$li] [where [= \$l.st "O"]] [where [> \$l.c \$l.r]] [group-by \$l.ok] [yield (\$key, "y")]]]]\n' + back, '']
	}
	for name, q in progs {
		want := fpd_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fs_pres_direct_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fs_pres_direct
				joined := g_fs_pres_joined
				kept := g_fs_pres_kept
				got := fpd_eval(q[0], false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer ${got.limit(160)} differs from the walker\'s ${want.limit(160)}'
				assert g_fs_pres_kept > kept, '${name} workers ${w} off ${off}: the map was not made from the kept keys'
				if off {
					assert g_fs_pres_direct == before, '${name} workers ${w} off: a range wrote its keys in place'
					assert g_fs_pres_joined == joined, '${name} workers ${w} off: the keys were joined on the workers'
				} else {
					assert g_fs_pres_direct > before, '${name} workers ${w}: every key was appended'
					if w > 1 && q[1] == 'join' {
						assert g_fs_pres_joined > joined, '${name} workers ${w}: the ranges\' keys were joined on the caller'
					}
				}
			}
		}
	}
}
