module code

import os

// fused_kept_rows_test.v — cx-core-code#309 (cx pivots TPC-H q21, q04 and q12, cx build
// --native): a selection worker (fs_kept_range) writes a chunk's kept rows straight into room it
// reserved for them — the chunk's kept count, and from the range's second chunk on the rows the
// range's rest would keep at the rate met so far (an eighth over) — and sets the length once a
// chunk. It appended them a row at a time, each append a call and a copy of eight bytes, the
// array grown by doubling: at SF1 on box-p (cell box-p-cea28, core b5fa5153, cx build --native,
// 1 ms samples) q21's selection workers spent 19 of their 54 ms in array_push, its memmove and
// array_ensure_cap. The answers stay the walker's bytes on 1, 2, 4 and 5 workers, in place on and
// off: comparisons of two text fields, an int [where], both, a [where] that keeps every row and
// one that keeps none.

fn fkr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,c,r,a,b'
	mut x := u64(309055)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ', 'zzzzzzzzzzzzzzzz', 'A']
	for i in 0 .. rows {
		mut q := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			q[j] = x >> 33
		}
		cd := '199${q[0] % 7 + 2}-0${q[1] % 9 + 1}-${q[2] % 19 + 10}'
		rd := if q[3] % 9 == 0 { cd } else { '199${q[3] % 7 + 2}-0${q[4] % 9 + 1}-${q[5] % 19 + 10}' }
		sb << '${i * 4 + 1},${int(q[0] % u64(rows / 4)) + 1},${q[1] % 7 + 10},${cd},${rd},${words[q[2] % 12]},${words[q[4] % 11]}'
	}
	return sb.join('\n') + '\n'
}

fn fkr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_selection_worker_writes_its_kept_rows_in_place() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-rows-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fs_kept_direct_off = false
		g_fa_sel_agg_off = false
	}
	// the kept-row list's writes (cx-core-code#273 slice 2 reads a filtered grouping of a packed
	// key through the selection, fused_sel_agg.v, and lists no kept row): this test reads the list's
	g_fa_sel_agg_off = true
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fkr_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fk: [cast \$r.fk :int], t: [cast \$r.t :int], c: \$r.c, r: \$r.r, a: \$r.a, b: \$r.b}]]]\n'
	wheres := {
		'date':  '[where [< \$l.c \$l.r]]'
		'word':  '[where [>= \$l.a \$l.b]]'
		'int':   '[where [> \$l.t 13]]'
		'both':  '[where [> \$l.t 12]] [where [< \$l.c \$l.r]]'
		'all':   '[where [<= \$l.c \$l.c]]'
		'none':  '[where [!= \$l.c \$l.c]]'
	}
	for name, w in wheres {
		prog := head +
			'  [?let [= \$late [?to-map [?for [in \$l \$o] ${w} [group-by \$l.fk] [yield (\$key, true)]]]]\n' +
			'    [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$late \$x.ok]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]]'
		walk := fkr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fs_kept_direct_off = off
			for workers in [1, 2, 4, 5] {
				g_fused_workers = workers
				before := g_fs_kept_direct
				ranked := g_fcr_ranked
				fused := fkr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off {
					assert g_fs_kept_direct == before, '${name} on ${workers}: in place off, yet a chunk was written in place'
				} else if g_fcr_ranked > ranked {
					// the selection workers ran (their comparison judged by rank): in place
					assert g_fs_kept_direct > before, '${name} on ${workers}: the kept rows were appended a row at a time'
				}
			}
		}
	}
	// the selection workers took the forms at all (else the assertions above read nothing)
	g_fs_kept_direct_off = false
	g_fused_workers = 4
	for name in ['date', 'both'] {
		before := g_fs_kept_direct
		fkr_eval(head +
			'  [?let [= \$late [?to-map [?for [in \$l \$o] ${wheres[name]} [group-by \$l.fk] [yield (\$key, true)]]]]\n' +
			'    [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$late \$x.ok]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]]', false)
		assert g_fs_kept_direct > before, '${name} workers 4: no chunk\'s kept rows were written in place'
	}
}
