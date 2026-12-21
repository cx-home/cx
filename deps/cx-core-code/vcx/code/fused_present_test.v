module code

import os

// fused_present_test.v — cx-core-code#269 (cx pivots H2O joins): the passes over a joined shaped
// record list that every H2O join query runs after its join,
//
//   [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]]
//   [$sum [?to-array [?for [in $r $jn] [= $w [$m:get $r "v2"]] [where [!= $w null]] [yield $w]]]]
//
// answer the walker's bytes and run on the columns: the second reads the cells of column v2 that
// are present and not null (a :left join's unmatched rows hold no v2: [$m:get] answers absent, and
// [!= absent null] is false), the [?to-array] of either is the same items, and the [$sum] of
// either folds the column with no node, record or frame per row. Before the fix the second ran on
// the walker (a record and a frame per joined row: 60–85 % of every join query's time at 1e6 rows,
// pvprof1) and the [?to-array] kept both off the column sum.

// fp_csv is fused_differential_test.v's fd_csv (an H2O-shaped x side); this file runs alone.
fn fp_csv(rows int) string {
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

const fp_join_load = "[= \$d [?for [in \$r \$x] [yield {id1: [cast \$r.id4 :int], id2: \$r.id2, id4: \$r.id1, v1: [cast \$r.v1 :int]}]]] [= \$s [?for [in \$r \$y] [yield {id1: [cast \$r.id1 :int], id4: \$r.id4, v2: [cast \$r.v2 :float]}]]]"

fn fp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fp_side_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id1,id4,v2'
	for i in 0 .. rows {
		sb << '${i % 120 + 1},id${(i * 7) % 90 + 1:03},${f64(i) * 0.5:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fp_head(xp string, yp string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=m]\n[?let [= \$x [\$csv:rows [\$io:open '${xp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      ${fp_join_load}\n"
}

const fp_inner = '[= \$jn [?to-array [?for [in \$a \$d] [in \$b \$s] [where [= \$a.id1 \$b.id1]] [yield {id1: \$a.id1, id2: \$a.id2, v1: \$a.v1, id4: \$b.id4, v2: \$b.v2}]]]]'
const fp_left = '[= \$jn [?to-array [\$join \$d \$s {on: "id4", type: :left, as: :records, suffix: "_y"}]]]'
const fp_present = '[?for [in \$r \$jn] [= \$w [\$m:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]'
const fp_project = '[?for [in \$r \$jn] [yield \$r.v1]]'

fn fp_files(tag string, xrows int, yrows int) (string, string, string) {
	dir := os.join_path(os.temp_dir(), 'cx-fused-present-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	xp := os.join_path(dir, 'x.csv')
	yp := os.join_path(dir, 'y.csv')
	os.write_file(xp, fp_csv(xrows)) or { panic(err) }
	os.write_file(yp, fp_side_csv(yrows)) or { panic(err) }
	return dir, xp, yp
}

// every pass answers the walker's bytes, and a fused pass answers it
fn test_the_passes_after_a_join_answer_as_the_walker_on_the_columns() {
	dir, xp, yp := fp_files('diff', 3000, 300)
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	effects_trace_disable()
	head := fp_head(xp, yp)
	cases := {
		'inner-present-sum':  '${fp_inner}\n  [\$sum [?to-array ${fp_present}]]]'
		'inner-present-list': '${fp_inner}\n  [?to-array ${fp_present}]]'
		'inner-present-seq':  '${fp_inner}\n  ${fp_present}]'
		'inner-project-sum':  '${fp_inner}\n  [\$sum [?to-array ${fp_project}]]]'
		'left-present-sum':   '${fp_left}\n  [\$sum [?to-array ${fp_present}]]]'
		'left-present-list':  '${fp_left}\n  [?to-array ${fp_present}]]'
		'left-present-bare':  '${fp_left}\n  [\$sum ${fp_present}]]'
		'left-project-sum':   '${fp_left}\n  [\$sum [?to-array ${fp_project}]]]'
	}
	// the fused runs of the join alone, per join form
	mut join_runs := map[string]u64{}
	for jt, jn in {
		'inner': fp_inner
		'left':  fp_left
	} {
		r0 := g_fused_runs
		fp_eval(head + '      ${jn}\n  [\$count \$jn]]', false)
		join_runs[jt] = g_fused_runs - r0
	}
	for name, q in cases {
		prog := head + '      ' + q
		walk := fp_eval(prog, true)
		before := g_fused_runs
		fused := fp_eval(prog, false)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk == fused, '${name}: the fused answer differs from the walker\'s: ${walk} / ${fused}'
		jr := join_runs[name.all_before('-')]
		assert g_fused_runs - before > jr, '${name}: no fused pass ran after the join (${g_fused_runs - before} runs, the join alone ${jr})'
	}
	// shapes the pass declines keep the walker's answer: a text column, a [where] of another
	// comparand, a yield of another binding, a rebound `!=`
	declined := {
		'text-column': '${fp_left}\n  [?to-array [?for [in \$r \$jn] [= \$w [\$m:get \$r "id4"]] [where [!= \$w null]] [yield \$w]]]]'
		'other-where': '${fp_left}\n  [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$m:get \$r "v2"]] [where [!= \$w 0.0e0]] [yield \$w]]]]]'
		'other-yield': '${fp_left}\n  [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$m:get \$r "v2"]] [where [!= \$w null]] [yield \$r.v1]]]]]'
	}
	for name, q in declined {
		prog := head + '      ' + q
		walk := fp_eval(prog, true)
		fused := fp_eval(prog, false)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk == fused, '${name}: the declined answer differs from the walker\'s'
	}
}

// the bound: the [$sum] of either pass over a joined list allocates no node per row — under one
// byte a joined row beyond the join itself (the walker's pass: a record and a frame a row, some
// hundreds of bytes)
fn test_the_sums_after_a_join_allocate_nothing_per_row() {
	dir, xp, yp := fp_files('alloc', 20000, 120)
	// the bound reads the sums' cost beyond the join: both programs gather the same columns
	// (cx-core-code#309: with the join's keep hint the count alone gathers one, the sums two more)
	g_fj_keep_test_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fj_keep_test_off = false
	}
	caps_set_all()
	effects_trace_disable()
	head := fp_head(xp, yp)
	for tag, jn in {
		'inner': fp_inner
		'left':  fp_left
	} {
		base := head + '      ${jn}\n  [\$count \$jn]]'
		sum := head + '      ${jn}\n  ([\$count \$jn], [\$sum [?to-array ${fp_project}]], [\$sum [?to-array ${fp_present}]])]'
		fp_eval(base, false) // warm: the program's own first-run costs
		a0 := gc_total_allocated()
		b := fp_eval(base, false)
		a1 := gc_total_allocated()
		s := fp_eval(sum, false)
		a2 := gc_total_allocated()
		assert !s.starts_with('ERR '), s
		rows := b.trim_space().int()
		cost := i64(a2 - a1) - i64(a1 - a0)
		println('${tag}: ${rows} joined rows, two sums: ${cost} bytes (${f64(cost) / f64(rows):.2f} a row)')
		assert rows > 10000, b
		assert cost < i64(rows), '${tag}: ${cost} bytes for ${rows} joined rows'
	}
}
