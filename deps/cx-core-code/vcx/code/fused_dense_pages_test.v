module code

import os

// fused_dense_pages_test.v — cx-core-code#309 (cx pivots TPC-H q04, cx build --native): the
// workers' dense grouping (fa_dense_groups_par) marks each key's first row and count in two arrays
// of one cell a key value — q04's $late: 6 million order keys, 24 MB each — that the pass alone
// reads. Each was a heap array, zero-filled on the calling thread before any worker started: at
// SF1 on box-p (cell box-p-cea28, core b5fa5153, 1 ms samples) 3 of the 5 ms the caller spent in
// the grouping. They are the pass's paged scratch (fa_scratch: fresh pages, zero as mapped, each
// first written by the worker that owns its offsets, unmapped when the groups are numbered;
// g_fa_dense_paged) — where a mapping is refused or the arrays are small, the heap's, as before.
// The groups, their order, first rows, counts and keys stay the one-thread walk's and the
// walker's on every worker count.

fn fdpg_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,lk'
	mut x := u64(309050)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ck: keys scattered over 1..60000, most met many times, some never; lk: q04's shape, runs
		// of four rows a key, ascending, with gaps
		ck := (r % 40000) / 2 * 3 + 1 + r % 2
		lk := i64(i / 4) * 3 + i64((i / 4) % 5)
		sb << '${i + 1},${ck},${lk}'
	}
	return sb.join('\n') + '\n'
}

fn fdpg_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_workers_dense_grouping_marks_in_paged_scratch() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dense-pages-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
		g_fa_scratch_min = 0
		g_fa_dense_pages_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 150,000 rows: three chunks, past the two-chunk floor of the workers' pass
	os.write_file(p, fdpg_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], lk: [cast \$r.lk :int]}]]]\n"
	qs := {
		// q04's $late, read back through [$map:get]
		'pres':    '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 112499, 112500, 112503, 200000]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'map-cnt': '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
		'ordered': '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'runs':    '[?to-array [?for [in \$x \$o] [group-by \$x.lk] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'whole':   '[\$count [?to-array [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, \$count)]]]]'
	}
	mut walks := map[string]string{}
	for name, q in qs {
		walk := fdpg_eval(head + '  ' + q + ']', true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		walks[name] = walk
	}
	for workers in [2, 3, 4, 7] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  ' + q + ']'
			// the arrays of this file's key spans (240 KB at most) are paged from 16 KB
			g_fa_scratch_min = 16384
			par := g_fa_dense_par
			paged := g_fa_dense_paged
			fused := fdpg_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert g_fa_dense_par > par, '${name} on ${workers}: no dense grouping was grouped on the workers'
			fa_scratch_settle()
			assert g_fa_scratch_live == 0, '${name} on ${workers}: ${g_fa_scratch_live} paged arrays were left mapped'
			$if macos {
				assert g_fa_dense_paged > paged, '${name} on ${workers}: the marks were heap arrays'
			} $else {
				assert g_fa_dense_paged == paged, '${name} on ${workers}: an array was mapped off macOS'
			}
			// arrays under the least size: the heap's, the same bytes
			g_fa_scratch_min = 0
			small := g_fa_dense_paged
			heap := fdpg_eval(prog, false)
			assert walks[name] == heap, '${name} on ${workers}, small: the fused answer differs from the walker\'s'
			assert g_fa_dense_paged == small, '${name} on ${workers}: arrays under the least size were mapped'
			// the switch: heap arrays, the same bytes
			g_fa_scratch_min = 16384
			g_fa_dense_pages_off = true
			off := g_fa_dense_paged
			plain := fdpg_eval(prog, false)
			g_fa_dense_pages_off = false
			assert walks[name] == plain, '${name} on ${workers}, off: the fused answer differs from the walker\'s'
			assert g_fa_dense_paged == off, '${name} on ${workers}, off: the marks were paged'
		}
	}
}
