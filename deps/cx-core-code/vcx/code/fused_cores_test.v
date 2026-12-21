module code

import os

// fused_cores_test.v — the core-count invariance corpus (cx-core-code#162's bar; columnar.md §5.6):
// a grouped comprehension over a shaped record list of several chunks answers byte-identically on
// 1, 2, 3, 4, 8 and 28 workers, and as the walker answers it. The file and the queries are
// fused_differential_test.v's (fc_csv is its fd_csv; a test file sees no other test file).

// three chunks of the layout (65,536 rows each, the last one short)
const fc_rows = 140000

fn fc_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id1,id2,id3,id4,id5,id6,v1,v2,v3'
	mut x := u64(12345)
	for _ in 0 .. rows {
		mut r := []u64{len: 9}
		for k in 0 .. 9 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		sb << 'id${r[0] % 100 + 1:03},id${r[1] % 100 + 1:03},id${r[2] % 1000 + 1:010},${
			r[3] % 100 + 1},${r[4] % 100 + 1},${r[5] % 2000 + 1},${r[6] % 5 + 1},${r[7] % 15 + 1},${f64(r[8] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

const fc_load = '[= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id2: \$r.id2, id3: \$r.id3, id4: [cast \$r.id4 :int], id5: [cast \$r.id5 :int], id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]'

const fc_queries = {
	'q1': '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [yield {id1: \$key, v1: [\$sum \$group/v1]}]]'
	'q2': '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.id1, \$r.id2)] [yield {id1: [\$nth \$key 1], id2: [\$nth \$key 2], v1: [\$sum \$group/v1]}]]'
	'q4': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]'
	'q6': '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.id5)] [yield {id4: [\$nth \$key 1], id5: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]'
	'ext': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, n: \$count, mx: [\$max \$group/v1], mn: [\$min \$group/v3], s3: [\$sum \$group/v3]}]]'
	'many': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id6)] [yield [?let [= \$m [\$max \$group/v1]] {id3: [\$nth \$key 1], n: \$count, s1: [\$sum \$group/v1], m3: [\$math:mean \$group/v3], d: [- \$m [\$min \$group/v3]], md: [\$math:median \$group/v3], sd: [\$math:stddev \$group/v1], top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]], c: [\$math:correlation \$group/v1 \$group/v3]}]]]'
	'q3': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]'
	'q5': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3]}]]'
	'q8': '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, largest2_v3: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]'
	'q10': '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]'
	'rest': '[?for [in \$r \$d] [= \$v2 \$r.v2] [= \$w \$r.id2] [group-by \$r.id4] [where [> \$count 55]] [order-by [\$sum \$group/v2] desc] [yield (\$key, \$count, \$w, \$v2, \$r.id1)]]'
}

// cx-core-code#301: the file runs under macOS's default soft limit of 256 open files — box-p's shell
// limit, where 'the hash join did not run' (an io:open failing with EMFILE after ~250
// evaluations, each leaving its handle open) — so the corpus answers the same whatever limit a
// box's shell carries.
const fc_nofile = u64(256)

fn testsuite_begin() {
	mut rl := C.rlimit{}
	assert C.getrlimit(int(C.RLIMIT_NOFILE), &rl) == 0
	rl.rlim_cur = fc_nofile
	assert C.setrlimit(int(C.RLIMIT_NOFILE), &rl) == 0, 'the soft open-file limit did not take 256'
}

fn fc_eval(prog string, walker bool, workers int) string {
	g_fused_force_off = walker
	g_fused_workers = workers
	// the io handles the evaluation opened are closed after it (a program's handles end with the
	// program, as the CLI's process does), so the corpus holds no descriptor across evaluations
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		g_fused_workers = 0
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_grouped_pass_answers_the_same_on_every_worker_count() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fc_csv(fc_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for name, q in fc_queries {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${fc_load}\n  ${q}]"
		walk := fc_eval(prog, true, 0)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		for k in [1, 2, 3, 4, 8, 28] {
			before := g_fused_runs
			got := fc_eval(prog, false, k)
			assert g_fused_runs > before, '${name} on ${k} workers: the fused pass did not run'
			assert got == walk, '${name} on ${k} workers differs from the walker'
		}
	}
}

// a side of fc_rows rows with unique keys (three chunks too): k is the row number, t its text
fn fc_side_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,t,w'
	for i in 1 .. rows + 1 {
		sb << '${i},id${i:010},${f64(i) * 0.25:.2f}'
	}
	return sb.join('\n') + '\n'
}

// the hash join on every worker count answers what it answers on one worker: the build side
// partitioned by key hash, the probe a range of chunks per worker (the walker's nested walk over
// 140,000 x 140,000 rows is the differential corpus's to check, on its smaller sides). Both sides
// load straight from the file's rows, so both are shaped record lists and the kernel takes them.
fn test_a_hash_join_answers_the_same_on_every_worker_count() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-join-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	xp := os.join_path(dir, 'x.csv')
	yp := os.join_path(dir, 'y.csv')
	os.write_file(xp, fc_csv(fc_rows)) or { panic(err) }
	os.write_file(yp, fc_side_csv(fc_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	side := "[= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], t: \$r.t, w: [cast \$r.w :float]}]]]"
	joins := {
		'int-kernel':  '[?for [in \$a \$e] [in \$b \$s] [where [= \$a.id6 \$b.k]] [yield {id6: \$a.id6, v1: \$a.v1, t: \$b.t, w: \$b.w}]]'
		'text-kernel': '[?for [in \$a \$e] [in \$b \$s] [where [= \$a.id3 \$b.t]] [yield {k: \$b.k, v3: \$a.v3}]]'
		'int-yield':   '[?for [in \$a \$e] [in \$b \$s] [where [= \$a.id6 \$b.k]] [yield [+ \$a.v1 \$b.w]]]'
		'join-left':   '[\$count [\$join \$e \$s {on: "k", type: :left}]/*]'
		'join-full':   '[\$count [\$join \$s \$e {on: "k", type: :full}]/*]'
		'join-recs':   '[\$join \$e \$s {on: "k", as: :records}]'
	}
	for name, q in joins {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${xp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      ${side}\n      [= \$e [?for [in \$r \$x] [yield {k: [cast \$r.id6 :int], id3: \$r.id3, id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
		one := fc_eval(prog, false, 1)
		assert !one.starts_with('ERR '), '${name}: ${one}'
		for k in [1, 2, 3, 4, 8, 28] {
			before := g_fused_runs
			got := fc_eval(prog, false, k)
			assert g_fused_runs > before, '${name} on ${k} workers: the hash join did not run'
			assert got == one, '${name} on ${k} workers differs from one worker'
		}
	}
}

// the matches as the probe's workers answered them read as their concatenation (columnar.md §5.6:
// the answer is the one-core answer): every run lo .. hi of FjMatches, whether one part holds it or
// it spans several (empty parts among them), is that run of the joined arrays, and flat is the
// joined arrays (cx-core-code#164: the gather reads the parts in place).
fn test_the_matches_read_in_parts_are_their_concatenation() {
	sizes := [3, 0, 5, 1, 0, 0, 4, 2]
	mut parts := []FjProbe{}
	mut offs := [0]
	mut wa := []int{}
	mut wb := []int{}
	mut v := 0
	for n in sizes {
		mut pa := []int{}
		mut pb := []int{}
		for _ in 0 .. n {
			pa << v
			pb << 1000 - v * 7
			v++
		}
		wa << pa
		wb << pb
		parts << FjProbe{
			ma: pa
			mb: pb
		}
		offs << offs[offs.len - 1] + n
	}
	m := FjMatches{
		parts: parts
		offs:  offs
		n:     wa.len
	}
	fa, fb := m.flat()
	assert fa == wa
	assert fb == wb
	for lo in 0 .. wa.len {
		for hi in lo + 1 .. wa.len + 1 {
			assert m.slice(0, lo, hi) == wa[lo..hi], 'left ${lo}..${hi}'
			assert m.slice(1, lo, hi) == wb[lo..hi], 'right ${lo}..${hi}'
		}
	}
	one := fj_matches_of(wa, wb)
	assert one.slice(0, 2, 9) == wa[2..9]
	assert one.slice(1, 0, wa.len) == wb
}

// a probe whose chunks match at different rates answers the walker's nested walk on every worker
// count: a probe range sizes its match arrays from its first chunk's matches (cx-core-code#164), so
// a first chunk that matches every row where the later ones match none, and one that matches none
// where the later ones match every row, are the two ends of that estimate. The probe side is the
// keys 1..fc_rows in order (three chunks); each build side keeps the keys of one end.
fn test_a_probe_whose_chunks_match_at_different_rates_answers_the_walk() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-skew-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	yp := os.join_path(dir, 'y.csv')
	os.write_file(yp, fc_side_csv(fc_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	lo := fc_rows / 4
	hi := fc_rows - fc_rows / 4
	builds := {
		'first-chunk-only': '[< [cast \$r.k :int] ${lo}]'
		'last-chunk-only':  '[> [cast \$r.k :int] ${hi}]'
	}
	for name, cond in builds {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], w: [cast \$r.w :float]}]]]\n      [= \$z [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      [= \$b [?for [in \$r \$z] [where ${cond}] [yield {k: [cast \$r.k :int], w: [cast \$r.w :float]}]]]\n  [?for [in \$a \$s] [in \$c \$b] [where [= \$a.k \$c.k]] [yield {k: \$a.k, w: \$c.w}]]]"
		// the build side reads the file a second time (a list built from $s by a filtered
		// yield is not a shaped list, and the join would not run); the keys are unique and
		// $b's rows are a part of $s's, so the join's answer is $b's rows in order: the
		// walker answers that in one pass, where walking the join itself would visit every
		// pair of the two sides
		want := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], w: [cast \$r.w :float]}]]]\n      [= \$z [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      [= \$b [?for [in \$r \$z] [where ${cond}] [yield {k: [cast \$r.k :int], w: [cast \$r.w :float]}]]]\n  [?for [in \$c \$b] [yield {k: \$c.k, w: \$c.w}]]]"
		walk := fc_eval(want, true, 0)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk.len > 2, '${name}: the expected answer is empty'
		for k in [1, 2, 3, 4, 8, 28] {
			before := g_fused_runs
			got := fc_eval(prog, false, k)
			assert g_fused_runs > before, '${name} on ${k} workers: the hash join did not run'
			assert got == walk, '${name} on ${k} workers differs from the walker'
		}
	}
}

// a key that matches more build rows than the probe's match arrays hold answers every pair
// (columnar.md §5.4: each left row's matches in build order): the probe writes a key's matches in
// place, growing its arrays first to the run's end where one key's run is longer than the arrays'
// doubling (cx-core-code#164) — 1,500 matches a left row (past the arrays' first 1,024), 100 left rows, on 1, 2, 4, 8 and 28 workers, as
// the walker's nested walk answers it.
fn test_a_key_with_more_matches_than_the_probe_holds_answers_every_pair() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lp := os.join_path(dir, 'l.csv')
	rp := os.join_path(dir, 'r.csv')
	mut ls := ['k,a']
	for i in 0 .. 100 {
		ls << '${i % 4},${i}'
	}
	mut rs := ['k,b']
	for i in 0 .. 6000 {
		rs << '${(i * 7) % 4},${i}'
	}
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n  [?for [in \$p \$l] [in \$q \$s] [where [= \$p.k \$q.k]] [yield (\$p.a, \$q.b)]]]"
	walk := fc_eval(prog, true, 0)
	assert !walk.starts_with('ERR '), walk
	assert walk.count('(') == 100 * 1500, 'the walk answers ${walk.count('(')} pairs'
	for k in [1, 2, 4, 8, 28] {
		before := g_fused_runs
		got := fc_eval(prog, false, k)
		assert g_fused_runs > before, 'on ${k} workers: the hash join did not run'
		assert got == walk, 'on ${k} workers the join differs from the walker'
	}
}

// columnar.md §5.4 (cx-core-code#164): the hash join answers, for each left row in order, the
// right rows in order whose key equals its key — also when one key holds most of a right side of
// two chunks and more, so the build partition that holds it keeps more rows than its share of the
// side (its kept rows outgrow the arrays sized at that share), on 1, 2, 4, 8 and 28 workers, as the
// walker answers.
fn test_a_build_partition_holding_most_of_the_right_side_answers_every_pair() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-skew-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lp := os.join_path(dir, 'l.csv')
	rp := os.join_path(dir, 'r.csv')
	ls := ['k,a', '3,0', '1,1', '9,2', '3,3', '0,4']
	mut rs := ['k,b']
	for i in 0 .. 140000 {
		rs << if i % 10 == 0 { '${i % 7},${i}' } else { '3,${i}' }
	}
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n  [?for [in \$p \$l] [in \$q \$s] [where [= \$p.k \$q.k]] [yield (\$p.a, \$q.b)]]]"
	walk := fc_eval(prog, true, 0)
	assert !walk.starts_with('ERR '), walk
	// key 3: 126,000 rows of every ten and the tenth rows i with i % 7 == 3; keys 1 and 0 likewise
	mut want := 0
	for lk in [3, 1, 9, 3, 0] {
		for i in 0 .. 140000 {
			rk := if i % 10 == 0 { i % 7 } else { 3 }
			if rk == lk {
				want++
			}
		}
	}
	assert walk.count('(') == want, 'the walk answers ${walk.count('(')} pairs, not ${want}'
	for k in [1, 2, 4, 8, 28] {
		before := g_fused_runs
		got := fc_eval(prog, false, k)
		assert g_fused_runs > before, 'on ${k} workers: the hash join did not run'
		assert got == walk, 'on ${k} workers the join differs from the walker'
	}
}

// columnar.md §5.4 (cx-core-code#164): the hash join answers, for each left row in order, the
// right rows in order whose key equals its key — for integer keys of every kind the build's key table
// holds: 0, negative keys, the int range's ends, keys spaced 2^20 apart, and 60,000 distinct keys, so a
// partition's table grows from its first 1,024 slots many times over, with a key seen again after
// those growths keeping its earlier rows; left keys present once, many times, and absent; on 1, 2 and
// 4 workers, as the walker answers.
fn test_int_keys_of_every_kind_through_a_growing_build_table_answer_every_pair() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-intkeys-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lp := os.join_path(dir, 'l.csv')
	rp := os.join_path(dir, 'r.csv')
	mut rkeys := []i64{}
	for i in 0 .. 60000 {
		rkeys << if i % 5 == 4 { i64((i / 5) * 7 % 1000 - 500) } else { i64(i - 30000) * 1048576 }
	}
	rkeys << i64(9223372036854775807)
	rkeys << i64(-9223372036854775807) - 1
	rkeys << 0
	rkeys << -500
	mut rs := ['k,b']
	for i, k in rkeys {
		rs << '${k},${i}'
	}
	lkeys := [i64(0), 9223372036854775807, i64(-9223372036854775807) - 1, -500, 499, 123, i64(5 - 30000) * 1048576,
		1, i64(59999 - 30000) * 1048576, 0, -7, i64(29999) * 1048576]
	mut ls := ['k,a']
	for i, k in lkeys {
		ls << '${k},${i}'
	}
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n  [?for [in \$p \$l] [in \$q \$s] [where [= \$p.k \$q.k]] [yield (\$p.a, \$q.b)]]]"
	walk := fc_eval(prog, true, 0)
	assert !walk.starts_with('ERR '), walk
	mut want := 0
	for lk in lkeys {
		for rk in rkeys {
			if rk == lk {
				want++
			}
		}
	}
	assert want > 30, 'the keys match ${want} pairs'
	assert walk.count('(') == want, 'the walk answers ${walk.count('(')} pairs, not ${want}'
	for k in [1, 2, 4, 8, 28] {
		before := g_fused_runs
		got := fc_eval(prog, false, k)
		assert g_fused_runs > before, 'on ${k} workers: the hash join did not run'
		assert got == walk, 'on ${k} workers the join differs from the walker'
	}
}

// columnar.md §5.4 (cx-core-code#164): the hash join answers, for each left row in order, the
// right rows in order whose key equals its key — over a right side of 140,000 rows (three chunks) whose
// integer keys are each held by one row, the same side with one key held by two rows (that key's
// partition holds its rows in order, the others one row a key), and a side whose first chunk's keys
// are all distinct and whose later chunks hold them again; left keys present once, many times, and
// absent; on 1, 2, 4, 8 and 28 workers, as the walker answers.
fn test_int_keys_each_held_by_one_row_answer_every_pair() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-uniqkeys-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lp := os.join_path(dir, 'l.csv')
	lkeys := [i64(0), -200000, 3, 6, 6, 1, 7, 219997, 219999, 220000, -199997, 300, 1000000, 6,
		50001, -3, 209997, 69999, 70000, -199985, 4, -199985, 219970]
	mut ls := ['k,a']
	for i, k in lkeys {
		ls << '${k},${i}'
	}
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for shape in ['one', 'dup', 'cycle'] {
		mut rkeys := []i64{}
		for i in 0 .. 140000 {
			rkeys << match shape {
				'cycle' { i64(i % 70000) }
				else { i64(i) * 3 - 200000 }
			}
		}
		if shape == 'dup' {
			rkeys[139990] = rkeys[5]
		}
		rp := os.join_path(dir, 'r-${shape}.csv')
		mut rs := ['k,b']
		for i, k in rkeys {
			rs << '${k},${i}'
		}
		os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n  [?for [in \$p \$l] [in \$q \$s] [where [= \$p.k \$q.k]] [yield (\$p.a, \$q.b)]]]"
		walk := fc_eval(prog, true, 0)
		assert !walk.starts_with('ERR '), '${shape}: ${walk}'
		mut want := 0
		for lk in lkeys {
			for rk in rkeys {
				if rk == lk {
					want++
				}
			}
		}
		assert want > 8, '${shape}: the keys match ${want} pairs'
		assert walk.count('(') == want, '${shape}: the walk answers ${walk.count('(')} pairs, not ${want}'
		for k in [1, 2, 4, 8, 28] {
			before := g_fused_runs
			got := fc_eval(prog, false, k)
			assert g_fused_runs > before, '${shape} on ${k} workers: the hash join did not run'
			assert got == walk, '${shape} on ${k} workers the join differs from the walker'
		}
	}
}

// similar.md §5.1, columnar.md §5.4 (cx-core-code#164): a :left join answered `as: :records` is
// its pairs — each left row in order with the right rows in order whose key equals its key — then
// each left row without a match, in left order, its right fields absent. Over a left side of
// 200,000 rows (four chunks) whose unmatched rows lie at its first and last rows, at each chunk's
// edges, in runs and alone, with left rows matching one right row and one matching three; on 1, 2,
// 3 and 4 workers (one probe part a worker), as the walker answers.
fn test_a_left_join_as_records_answers_its_pairs_then_its_unmatched_rows_on_every_worker_count() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-leftrec-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nl := 200000
	mut lkeys := []int{len: nl}
	for i in 0 .. nl {
		edge := i % 65536
		lkeys[i] = if i < 10 || i >= nl - 10 || edge < 3 || edge > 65532 || i % 7 == 0
			|| (i >= 100000 && i < 100500) {
			-1 - i % 5
		} else {
			i % 100
		}
	}
	mut ls := ['k,a']
	for i, k in lkeys {
		ls << '${k},${i}'
	}
	lp := os.join_path(dir, 'l.csv')
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	// right keys 0 .. 99 once each, key 5 three times (rows 5, 100, 101)
	mut rkeys := []int{len: 100, init: index}
	rkeys << 5
	rkeys << 5
	mut rs := ['k,b']
	for j, k in rkeys {
		rs << '${k},${j}'
	}
	rp := os.join_path(dir, 'r.csv')
	os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
	mut pairs := 0
	mut lone := 0
	for k in lkeys {
		n := if k == 5 { 3 } else if k >= 0 { 1 } else { 0 }
		pairs += n
		if n == 0 {
			lone++
		}
	}
	assert lone > 25000 && pairs > 160000, '${lone} unmatched rows, ${pairs} pairs'
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n      [= \$j [\$join \$l \$s {on: \"k\", type: :left, as: :records}]]\n"
	// the answer's count, and the records at its seams ([\$nth] counts from 1): the first and
	// fourth pairs, the last pair, the first and last unmatched rows
	prog := head + '  ([\$count \$j], [\$nth \$j 1], [\$nth \$j 4], [\$nth \$j ${pairs}], [\$nth \$j ${pairs + 1}], [\$nth \$j ${pairs + lone}], \$j)]'
	walk := fc_eval(prog, true, 0)
	assert !walk.starts_with('ERR '), walk
	// left rows 0 .. 9 are unmatched, 10 .. 13 match their own key; 199989 is the last matched
	// row; 0 and 199999 the first and last unmatched (keys -1 and -5)
	seams := '(${pairs + lone}, {k: 10, a: 10, b: 10}, {k: 13, a: 13, b: 13}, {k: 89, a: 199989, b: 89}, {k: -1, a: 0}, {k: -5, a: 199999}, ('
	assert walk.starts_with(seams), 'the walk answers ${walk[..200]}'
	for k in [1, 2, 3, 4, 8, 28] {
		before := g_fused_runs
		got := fc_eval(prog, false, k)
		assert g_fused_runs > before, 'on ${k} workers: the hash join did not run'
		assert got == walk, 'on ${k} workers the :left join differs from the walker'
	}
}

// columnar.md §5.4 (cx-core-code#164): the hash join answers, for each left row in order, the right
// rows in order whose key equals its key — over a right side of 270,000 rows (five chunks, so each
// worker scatters its own run of chunks into the partitions) whose first half holds each key two or
// three times in rows that lie in different chunks, whose second half holds new keys once each, with
// the int range's ends, 0 and -1 in different chunks; left keys present once, many times, and
// absent; on 1, 2, 3, 4, 8 and 28 workers, as the walker answers and as the rows count.
fn test_int_keys_scattered_into_partitions_answer_every_pair_in_row_order() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cores-scatter-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut rkeys := []i64{}
	for r in 0 .. 270000 {
		rkeys << if r < 135000 { i64(r % 50000) * 7 - 100000 } else { i64(r) * 3 + 1000000 }
	}
	rkeys[1] = 9223372036854775807
	rkeys[70000] = -9223372036854775807 - 1
	rkeys[140000] = 0
	rkeys[269999] = -1
	rkeys[200000] = 9223372036854775807
	mut rs := ['k,b']
	for i, k in rkeys {
		rs << '${k},${i}'
	}
	rp := os.join_path(dir, 'r.csv')
	os.write_file(rp, rs.join('\n') + '\n') or { panic(err) }
	lkeys := [i64(-100000), 9223372036854775807, -9223372036854775807 - 1, 0, -1, 5, 249993,
		-100000 + 7 * 49999, 1000000 + 3 * 135000, 1000000 + 3 * 269998, -100000 + 7 * 2, 12,
		-100000, 2, 1000000 + 3 * 200001, -100000 + 7 * 34999]
	mut ls := ['k,a']
	for i, k in lkeys {
		ls << '${k},${i}'
	}
	lp := os.join_path(dir, 'l.csv')
	os.write_file(lp, ls.join('\n') + '\n') or { panic(err) }
	mut want := []string{}
	for i, lk in lkeys {
		for j, rk in rkeys {
			if rk == lk {
				want << '(${i}, ${j})'
			}
		}
	}
	assert want.len == 27, '${want.len} pairs'
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${rp}' \"r\"]]]\n      [= \$l [?for [in \$r \$x] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int]}]]]\n      [= \$s [?for [in \$r \$y] [yield {k: [cast \$r.k :int], b: [cast \$r.b :int]}]]]\n  [?for [in \$p \$l] [in \$q \$s] [where [= \$p.k \$q.k]] [yield (\$p.a, \$q.b)]]]"
	walk := fc_eval(prog, true, 0)
	// a comprehension at the top answers each pair on its own line
	assert walk == want.join('\n'), 'the walk answers ${walk[..120]}'
	for k in [1, 2, 3, 4, 8, 28] {
		before := g_fused_runs
		got := fc_eval(prog, false, k)
		assert g_fused_runs > before, 'on ${k} workers: the hash join did not run'
		assert got == walk, 'on ${k} workers the join differs from the walker'
	}
}

// cx-core-code#271's bar, as written: the core-count invariance corpus gives byte-identical
// answers at k = 1, 4, 8 and 28 on every case. Every case of this file (a test that counts the
// fused runs) loops over worker counts that hold all four, so a case added on fewer counts is red
// here rather than quietly narrower than the bar.
const fc_bar_cores = [1, 4, 8, 28]

fn test_every_case_of_the_corpus_runs_on_one_four_eight_and_twenty_eight_workers() {
	src := os.read_file(@FILE) or { panic(err) }
	mut cases := 0
	for chunk in src.split('\nfn test_')[1..] {
		name := chunk.all_before('(')
		body := chunk.all_before('\n}\n')
		if !body.contains('g_fused_runs' + ' > before') {
			continue
		}
		cases++
		loops := body.split('for k in' + ' [')[1..]
		assert loops.len > 0, '${name}: no worker-count loop'
		for l in loops {
			ks := l.all_before(']').split(',').map(it.trim_space().int())
			for want in fc_bar_cores {
				assert want in ks, '${name}: its worker counts ${ks} leave out ${want}'
			}
		}
	}
	assert cases >= 9, 'the corpus reads ${cases} cases'
}
