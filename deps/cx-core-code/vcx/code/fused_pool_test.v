module code

import os

// fused_pool_test.v — cx-core-code#309 (the column engine for cx pivots), piece 78 (pool): a fused
// pass's workers are kept across passes (fused_pool.v). q21 spawned ~120 threads a query and its
// caller spent ~10 % of the query's samples creating, joining and deallocating them (cell
// box-p-cea34, a profile-only copy of ten queries, cx build --native, box-p arm64).
//
// fw_run runs each part once, on 2 .. 16 parts, a thousand passes in a row (the same workers); a
// part's own fw_run (the pool is taken) and the switch off spawn instead, with the same parts. A
// grouping by a key in order, a [?to-map] of distinct counts, a [where] and a join run their
// passes on the pool on 1, 4 and 8 workers with the walker's bytes, and the same bytes with the
// pool off (g_fw_pool_off) — counted as the pool's (g_fw_pool_runs) or spawned
// (g_fw_pool_spawned).

fn test_fw_run_runs_each_part_once_on_the_kept_workers() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	defer {
		g_fw_pool_off = false
	}
	for off in [false, true] {
		g_fw_pool_off = off
		r0 := g_fw_pool_runs
		s0 := g_fw_pool_spawned
		mut passes := 0
		for k in 0 .. 1000 {
			t := 2 + k % 15
			mut hits := []int{len: t}
			hp := unsafe { &int(hits.data) }
			fw_run(t, fn [hp] (i int) {
				unsafe {
					hp[i] += i + 1
				}
			})
			for i in 0 .. t {
				assert hits[i] == i + 1, 'pass ${k} (${t} parts, off ${off}): part ${i} ran ${hits[i]} / ${
					i + 1} times'
			}
			passes++
		}
		if off {
			assert g_fw_pool_runs == r0, 'the pool ran a pass with the switch off'
			assert g_fw_pool_spawned - s0 == u64(passes), 'a pass with the switch off was not spawned'
		} else {
			assert g_fw_pool_runs - r0 == u64(passes), 'the pool ran ${g_fw_pool_runs - r0} of ${passes} passes'
			assert g_fw_pool_spawned == s0, 'a pass spawned while the pool was free'
		}
	}
}

fn test_a_parts_own_pass_spawns_while_the_pool_runs() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	r0 := g_fw_pool_runs
	s0 := g_fw_pool_spawned
	mut sums := []int{len: 4}
	sp := unsafe { &int(sums.data) }
	fw_run(4, fn [sp] (i int) {
		mut inner := []int{len: 3}
		ip := unsafe { &int(inner.data) }
		fw_run(3, fn [ip, i] (j int) {
			unsafe {
				ip[j] = (i + 1) * 10 + j
			}
		})
		unsafe {
			sp[i] = inner[0] + inner[1] + inner[2]
		}
	})
	for i in 0 .. 4 {
		assert sums[i] == 3 * ((i + 1) * 10) + 3, 'part ${i}: its own pass answered ${sums[i]}'
	}
	assert g_fw_pool_runs - r0 == 1, 'the outer pass did not run on the pool'
	assert g_fw_pool_spawned - s0 == 4, 'the parts own passes were not spawned (${g_fw_pool_spawned - s0})'
}

fn fwp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 120,000 rows: `ok` in order (runs of 1 to 7 rows), `sk` 0 .. 39, `q` 1 .. 50, `v` a float
fn fwp_csv(dir string) (string, string) {
	mut sb := []string{cap: 120001}
	sb << 'ok,sk,q,v'
	mut x := u64(309078)
	mut key := i64(1)
	mut left := 2
	for _ in 0 .. 120000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = int(r[1] % 7) + 1
		}
		left--
		sb << '${key},${r[2] % 40},${r[3] % 50 + 1},${r[1] % 1000}.${r[2] % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	mut sv := []string{cap: 41}
	sv << 'sk,name'
	for i in 0 .. 40 {
		sv << '${i},s${i % 7}'
	}
	ps := os.join_path(dir, 'sv.csv')
	os.write_file(ps, sv.join('\n') + '\n') or { panic(err) }
	return p, ps
}

fn fwp_head(p string, ps string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n" +
		'      [= \$sv [?for [in \$r \$r1] [yield {sk: [cast \$r.sk :int], name: \$r.name}]]]\n'
}

fn test_the_fused_passes_run_on_the_kept_workers_with_the_walkers_answers() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-pool-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fw_pool_off = false
	}
	caps_set_all()
	effects_trace_disable()
	p, ps := fwp_csv(dir)
	h := fwp_head(p, ps)
	progs := [
		// q18's shape: sums per key in order
		h + '  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.ok]\n' +
			'      [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]]]]\n',
		// q21's shape: a [?to-map] of each key's count of distinct values
		h + '      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 1])]\n',
		// a [where] then a grouping by a small key
		h + '  [?to-array [?for [in \$l \$li] [where [> \$l.q 20]] [= \$v \$l.v] [group-by \$l.sk]\n' +
			'      [order-by \$key] [yield {k: \$key, sv: [\$sum \$group/v], c: \$count}]]]]\n',
		// a lookup of a map built from a list, grouped by the looked-up text
		h + '      [= \$nm [?for-map [in \$s \$sv] [yield-map \$s.sk \$s.name]]]\n' +
			'  [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$nm \$l.sk]]] [group-by [\$map:get \$nm \$l.sk]]\n' +
			'      [order-by \$count desc \$key] [yield {n: \$key, c: \$count}]]]]\n',
	]
	names := ['sums', 'distinct-map', 'where', 'lookup']
	for pi, prog in progs {
		want := fwp_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4, 8] {
			for off in [false, true] {
				g_fused_workers = w
				g_fw_pool_off = off
				runs0 := g_fused_runs
				r0 := g_fw_pool_runs
				s0 := g_fw_pool_spawned
				got := fwp_eval(prog, false)
				assert got == want, '${names[pi]} workers ${w} pool-off ${off}: fused answer differs from the walker'
				assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
				if w > 1 && !off {
					assert g_fw_pool_runs > r0, '${names[pi]} workers ${w}: no pass ran on the kept workers'
				}
				if off {
					assert g_fw_pool_runs == r0, '${names[pi]} workers ${w}: a pass ran on the pool with it off'
				}
				if w > 1 && off {
					assert g_fw_pool_spawned > s0, '${names[pi]} workers ${w}: no pass spawned with the pool off'
				}
			}
		}
	}
}

// Piece 78 (pool), the lanes: TPC-H q01's float sums by a few text keys fold their lanes split by
// group over the workers (fl_lane_split): the lanes' bucket pass (fl_lane_buckets) and the split
// folds (fl_lane_split_run) run on the kept workers too. With only the list scan on them, q01 read
// 13.7 -> 15.9 ms (pool off -> on, x5 medians, cell box-p-cea37, cx build --native, box-p arm64):
// its lane passes spawned fresh threads beside the parked ones. The answers are the walker's bytes
// on 4 and 8 workers, the split counted (g_fl_lane_splits), and three passes on the pool.
fn test_the_lane_split_passes_run_on_the_kept_workers() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-pool-lanes-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_split_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	mut sb := []string{cap: 120001}
	sb << 'fl,st,q,v'
	mut x := u64(309781)
	for _ in 0 .. 120000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${['A', 'N', 'R'][r % 3]},${['F', 'O'][(r >> 3) % 2]},${(r >> 5) % 50 + 1},${(r >> 9) % 100000}.${(r >> 7) % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {fl: \$r.fl, st: \$r.st, q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n' +
		'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [= \$w [* \$l.v 0.5e0]] [group-by (\$l.fl, \$l.st)] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], sw: [\$sum \$group/w], av: [\$avg \$group/v], n: \$count}]]]]\n'
	want := fwp_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), want.limit(200)
	g_fl_lane_split_min = 1000
	for w in [4, 8] {
		g_fused_workers = w
		ls0 := g_fl_lane_splits
		r0 := g_fw_pool_runs
		got := fwp_eval(prog, false)
		assert got == want, 'workers ${w}: the fused answer differs from the walker'
		assert g_fl_lane_splits > ls0, 'workers ${w}: the lanes were not split by group'
		assert g_fw_pool_runs - r0 >= 3, 'workers ${w}: ${g_fw_pool_runs - r0} passes on the pool (the scan, the buckets, the splits)'
	}
}
