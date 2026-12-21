module code

import os

// fused_push_probe_test.v — https://github.com/cx-home/cx-core-code/issues/339 S2 (reserve + write; piece P1
// fa-push-probe; H2O g10 on one core). fa_scan opened each new group by appending its cells one at a
// time — first row, count, and per summed column sum / max / min / cell count — each `<<` a call to
// array_push and a one-element memmove; the answer chunks built their per-group columns by `.map`, an
// array_push a group too. In the symbolised profile of g10 (box-p, `sample`, CX_FUSED_WORKERS=1, 10 M
// groups) those pushes were 27.0 % of the query. Now a chunk makes room once for the groups its rows can
// open and fa_scan writes a new group's cells in place (g_fa_push_ptr counts them, g_fa_push_appends
// reads 0); the answer chunk writes its columns by index (g_fa_answer_ptr, g_fa_answer_appends 0).
// g_fa_push_off / CX_FA_PUSH=0: appended as before. Every answer is the walker's on 1, 4 and 5 workers,
// on and off.

fn fpp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,s,n,m,v1,v3'
	mut x := u64(339201)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// a: 100 texts; s: 40,000 ints; n: 150,000 ints (past fa_pack_span, as H2O id6); m: 2,000 ints;
		// v1 an int, v3 a float
		sb << 'id${r % 100 + 1:03},${(r >> 7) % 40000 + 1},${(r >> 9) % 150000 + 1},${(r >> 3) % 2000 + 1},${(r >> 20) % 5 + 1},${(r >> 11) % 100000}.25'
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

fn test_a_new_groups_are_written_in_place() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-push-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_push_off = false
	}
	p := os.join_path(dir, 'g.csv')
	os.write_file(p, fpp_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$d [?for [in \$r \$r0] [yield {a: \$r.a, s: [cast \$r.s :int], n: [cast \$r.n :int], m: [cast \$r.m :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n"
	// name -> (query, the scan's route opens groups on 1 worker: the push counters must move)
	cases := {
		// g10's shape: a tuple key of a text and ints, an int and a float sum and a count; ~every row its own group
		'tuple':  '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.a, \$r.n, \$r.m)] [yield {a: [\$nth \$key 1], n: [\$nth \$key 2], m: [\$nth \$key 3], v1: [\$sum \$group/v1], v3: [\$sum \$group/v3], count: \$count}]]]'
		// a packed tuple key of two small ints
		'pack':   '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.m, \$r.v1)] [yield {m: [\$nth \$key 1], k: [\$nth \$key 2], v1: [\$sum \$group/v1], count: \$count}]]]'
		// g5's shape: one int key past fa_pack_span, int and float sums
		'wide':   '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.n] [yield {n: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}]]]'
		// one text key: an int sum and a mean of ints
		'text':   '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.a] [yield {a: \$key, v1: [\$sum \$group/v1], mv: [\$math:mean \$group/v1], count: \$count}]]]'
		// one int key within a slot map's span
		'narrow': '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.s] [yield {s: \$key, v1: [\$sum \$group/v1], count: \$count}]]]'
	}
	mut tuple_seen := false
	for name, q in cases {
		// the answer read back as its row count, a few rows and a checksum of every cell
		prog := head + '      [= \$x ' + q + ']\n  ([\$count \$x], [\$nth \$x 1], [\$nth \$x 7], [\$nth \$x [\$count \$x]], [?reduce \$x [using [?fn (\$acc \$row) [+ \$acc [?reduce [?for [in \$c [\$map:values \$row]] [yield [?if [= [\$kind-of \$c] :string] [then 1.0e0] [else [cast \$c :float]]]]] [using [?fn (\$b \$c) [+ \$b \$c]]] [init 0.0e0]]]]] [init 0.0e0]])]'
		walk := fpp_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		for off in [false, true] {
			g_fa_push_off = off
			for workers in [1, 4, 5] {
				g_fused_workers = workers
				app0 := g_fa_push_appends
				ptr0 := g_fa_push_ptr
				aapp0 := g_fa_answer_appends
				aptr0 := g_fa_answer_ptr
				fused := fpp_eval(prog, false)
				assert walk == fused, '${name} on ${workers} (push off ${off}): the fused answer ${fused.limit(300)} differs from the walker\'s ${walk.limit(300)}'
				app := g_fa_push_appends - app0
				ptr := g_fa_push_ptr - ptr0
				aapp := g_fa_answer_appends - aapp0
				aptr := g_fa_answer_ptr - aptr0
				if off {
					// as before: no cell is written in place
					assert ptr == 0, '${name} on ${workers} (push off): ${ptr} groups written in place'
					assert aptr == 0, '${name} on ${workers} (push off): ${aptr} answer chunks written in place'
				} else {
					// no new group's cells and no answer column are appended on any route, any worker count
					assert app == 0, '${name} on ${workers}: ${app} groups opened by appends'
					assert aapp == 0, '${name} on ${workers}: ${aapp} answer chunks built by appends'
				}
				if name == 'tuple' && workers == 1 {
					// g10's route: the hashed scan opens ~every row's group and the answer is chunked
					tuple_seen = true
					if off {
						assert app > 0, 'tuple on 1 worker (push off): no group opened by the scan (appends ${app})'
						assert aapp > 0, 'tuple on 1 worker (push off): no answer chunk built (appends ${aapp})'
					} else {
						assert ptr > 0, 'tuple on 1 worker: no group written in place (ptr ${ptr}, appends ${app})'
						assert aptr > 0, 'tuple on 1 worker: no answer chunk written by index (ptr ${aptr}, appends ${aapp})'
					}
				}
			}
		}
	}
	assert tuple_seen
}
