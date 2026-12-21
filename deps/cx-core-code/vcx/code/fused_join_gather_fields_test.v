module code

import os

// fused_join_gather_fields_test.v — cx-core-code#309 piece 149 (gather_fields): a hash join whose
// matches fill fewer chunks than there are workers gathers its answer a (chunk, field) at a time
// on every worker, where it gathered a chunk a worker.
//
// TPC-H q14 joins lineitem to part with the month's [where] judged before the join (fj_pre_rows):
// ~75,000 matches, two chunks — so fj_gather_on ran on two workers, each gathering its chunk's
// four fields one after another (box-1 arm64, cx build --native of cx-core-code column-engine-a/
// mine-r71 4c5ecd70, q14 x20 under sample, STREAMS/state/measure/bin/column-engine-a/prof-cea80/
// q14.s1.sample.txt: cx__gather_scatter on two threads, 15 and 3 samples, under fj_gather_chunks;
// ShapedRecordList_gather_field_by 25 of the join's 41 caller samples). The columns are the same
// gathers: the same cells in the same chunks.

fn fjg_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 30,000 rows, k in -50 .. 649 (some keys below and above every right key); y: the rows `ys`
fn fjg_csvs(dir string, tag string, nx int, ykeys []i64) (string, string) {
	mut xs := []string{cap: nx + 1}
	xs << 'k,a,v1'
	mut x := u64(309142)
	for i in 0 .. nx {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		xs << '${i64(r % 700) - 50},${i},${r % 1000}.${r % 100:02}'
	}
	mut ys := []string{cap: ykeys.len + 1}
	ys << 'k,e,v2'
	for i, k in ykeys {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${k},y${i},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x-${tag}.csv')
	py := os.join_path(dir, 'y-${tag}.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn fjg_prog(px string, py string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn],\n' +
		'     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]})]]\n'
}

fn test_a_join_of_few_chunks_gathers_a_field_a_worker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-gather-fields-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_gather_fields_off = false
	}
	caps_set_all()
	effects_trace_disable()
	mut all := []i64{}
	for k in -50 .. 650 {
		all << k
	}
	mut half := []i64{}
	for k in -50 .. 650 {
		if k % 2 == 0 {
			half << k
		}
	}
	// [x rows, the y keys, the workers that split, the workers that do not]
	// 'two': ~100,000 matches (two chunks); 'one': ~50,000 matches (one chunk)
	cases := {
		'two': [100000, 0]
		'one': [100000, 1]
	}
	mut split := u64(0)
	for name, c in cases {
		px, py := fjg_csvs(dir, name, c[0], if c[1] == 0 { all } else { half })
		prog := fjg_prog(px, py)
		want := fjg_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for workers in [1, 2, 4, 7] {
			g_fused_workers = workers
			before := g_fj_gather_fields
			got := fjg_eval(prog, false)
			assert got == want, '${name} on ${workers}: the fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			n := g_fj_gather_fields - before
			if workers == 1 || (name == 'two' && workers == 2) {
				// as many chunks as workers (or one worker): a chunk a worker, as before
				assert n == 0, '${name} on ${workers}: the gather split by field with a chunk a worker to give'
			} else {
				assert n > 0, '${name} on ${workers}: the gather of fewer chunks than workers did not split by field'
			}
			split += n
			g_fj_gather_fields_off = true
			b2 := g_fj_gather_fields
			off := fjg_eval(prog, false)
			g_fj_gather_fields_off = false
			assert off == want, '${name} on ${workers}: the answers differ with the switch'
			assert g_fj_gather_fields == b2, '${name} on ${workers}: the switch did not hold'
		}
	}
	assert split > 0
}
