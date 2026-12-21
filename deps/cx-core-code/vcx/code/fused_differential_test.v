module code

import os
import cx

// fused_differential_test.v — the walker/kernel differential corpus (cx-core-code#161's bar):
// every program here answers byte-identically on the walker (g_fused_force_off) and through the
// fused passes (fused_list.v over a shaped record list, fused_for_*.v over a file's csv:rows),
// and the fused side is checked to have run where the program is in its shape.

const fd_rows = 6000

// fd_csv is an H2O group-by-shaped file: three text ids (id1, id2 of 100 values, id3 of 1,000),
// three int ids, two small ints and a float, from a fixed linear congruential sequence.
fn fd_csv(rows int) string {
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

const fd_load = '[= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id2: \$r.id2, id3: \$r.id3, id4: [cast \$r.id4 :int], id5: [cast \$r.id5 :int], id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]'

// the queries over the loaded list (H2O group-by q1-q10 as cx writes them) and over the file's
// rows directly (the end-to-end form); `fused` marks a program a fused pass answers
struct FdCase {
	name  string
	query string
	list  bool // over the loaded list $d (else over the file's rows $x)
	fused bool
}

const fd_cases = [
	FdCase{'q1', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [yield {id1: \$key, v1: [\$sum \$group/v1]}]]', true, true},
	FdCase{'q2', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.id1, \$r.id2)] [yield {id1: [\$nth \$key 1], id2: [\$nth \$key 2], v1: [\$sum \$group/v1]}]]', true, true},
	FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
	FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
	FdCase{'q5', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3]}]]', true, true},
	FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.id5)] [yield {id4: [\$nth \$key 1], id5: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]', true, true},
	FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
	FdCase{'q8', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, largest2_v3: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]', true, true},
	FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by (\$r.id2, \$r.id4)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v2]] {id2: [\$nth \$key 1], id4: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
	FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
	// the extremes and a stddev over ints, a count, a float sum (the aggregate kernels)
	FdCase{'ext', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.id5)] [yield {id2: [\$nth \$key 1], n: \$count, mx: [\$max \$group/v1], mn: [\$min \$group/v3], sd: [\$math:stddev \$group/v1], s3: [\$sum \$group/v3], md: [\$math:median \$group/v3]}]]', true, true},
	// many groups (the partitioned pass): every aggregate kind, a [?let] yield
	FdCase{'many', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id6)] [yield [?let [= \$m [\$max \$group/v1]] {id3: [\$nth \$key 1], n: \$count, s1: [\$sum \$group/v1], m3: [\$math:mean \$group/v3], d: [- \$m [\$min \$group/v3]], md: [\$math:median \$group/v3], sd: [\$math:stddev \$group/v1], top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]], c: [\$math:correlation \$group/v1 \$group/v3]}]]]', true, true},
	// an order-by of the groups and a [?str] yield (cx-core-data#83 row 5's report; columnar.md
	// §5.3: $group is not materialized for an aggregate, §5.5: the order-by a stable sort): an int
	// key in order, a dictionary text key descending into a map literal, an aggregate's order with
	// ties (first appearance breaks them) over a tuple key's parts, many groups by a key part
	FdCase{'ord-str', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id4] [order-by \$key] [yield [?str "{\$key}={[\$sum \$group/v1]}"]]]', true, true},
	FdCase{'ord-desc', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id1] [order-by \$key desc] [yield {id1: \$key, n: \$count, s1: [\$sum \$group/v1], m3: [\$math:mean \$group/v3]}]]', true, true},
	FdCase{'ord-agg', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.id5)] [order-by [\$sum \$group/v1] desc] [yield [?str "{[\$nth \$key 1]}/{[\$nth \$key 2]} n={\$count} s={[\$sum \$group/v1]} m={[\$math:mean \$group/v3]}"]]]', true, true},
	FdCase{'ord-many', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id6)] [order-by [\$nth \$key 2]] [yield [?str "{[\$nth \$key 1]}-{[\$nth \$key 2]}:{[\$sum \$group/v3]}"]]]', true, true},
	// the rest after the barrier: an order-by, a filter, the representative's own values
	// a field's column summed and read out (fused_project.v, cx-core-data#83): an int and a float column
	FdCase{'colsum', '([\$sum [?for [in \$r \$d] [yield \$r.v1]]], [\$sum [?for [in \$r \$d] [yield \$r.v3]]], [?for [in \$r \$d] [yield \$r.id4]])', true, true},
	FdCase{'rest', '[?for [in \$r \$d] [= \$v2 \$r.v2] [= \$w \$r.id2] [group-by \$r.id4] [where [> \$count 55]] [order-by [\$sum \$group/v2] desc] [yield (\$key, \$count, \$w, \$v2, \$r.id1)]]', true, true},
	// cx pivots [having] (cx-core-code#248): the groups' filter after the barrier, on an aggregate,
	// with an order-by and a limit after it; over a tuple key on a float mean; end to end on a count
	FdCase{'having', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id4] [having [> [\$sum \$group/v1] 180]] [order-by [\$sum \$group/v1] desc] [limit 10] [yield {id4: \$key, v1: [\$sum \$group/v1], n: \$count}]]', true, true},
	FdCase{'having-tuple', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id4)] [having [> [\$math:mean \$group/v3] 50.0e0]] [yield {id1: [\$nth \$key 1], id4: [\$nth \$key 2], n: \$count, m: [\$math:mean \$group/v3]}]]', true, true},
	// cx pivots [order-by (K1 desc, K2)] (cx-core-code#254): the groups by an aggregate descending,
	// ties by the key ascending
	FdCase{'ord-tuple', '[?for [in \$r \$d] [= \$v2 \$r.v2] [group-by \$r.id4] [order-by ([\$sum \$group/v2] desc, \$key)] [yield (\$key, [\$sum \$group/v2])]]', true, true},
	// cx pivots [$avg] (cx-core-code#249): the mean of an int and a float column beside
	// $math:mean, and a decimal mean under a rounding context end to end
	FdCase{'avg', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id2] [yield {id2: \$key, a1: [\$avg \$group/v1], a3: [\$avg \$group/v3], m3: [\$math:mean \$group/v3]}]]', true, true},
	// a decimal column read by $sum and $avg in groups past group_sum_chunk: the folded column keeps its count
	FdCase{'avg-dec-fold', '[?for [in \$r \$d] [= \$v [cast \$r.v3 :decimal]] [group-by \$r.v1] [yield {v1: \$key, n: \$count, s: [\$sum \$group/v], a: [\$avg \$group/v {precision: 18 mode: :half-up}]}]]', true, true},
	// over the file's rows the CSV pass folds [$sum] columns only: an [$avg] column leaves the program to the walker
	FdCase{'avg-ctx-e2e', '[?for [in \$r \$x] [= \$v [cast \$r.v3 :decimal]] [group-by \$r.id1] [yield [\$str:format "{}={}" (\$key, [\$avg \$group/v {precision: 18 mode: :half-up}])]]]', false, false},
	// cx pivots [pivot-by] (cx-core-code#250): the cross-tab of a group key by a second key, over
	// the list and over the file's rows: a plain cross-tab runs as its [group-by (K, P)] through
	// the fused passes (pivot_by_cells_pass — over the file the CSV pass takes it; over the list
	// the grouped pass, no aggregate kernel), its rows assembled from the cells
	FdCase{'pivot', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [pivot-by \$r.id2] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]', true, true},
	FdCase{'pivot-e2e', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [group-by \$r.id1] [pivot-by \$r.id2 in ("id001", "id002")] [yield {id1: \$key, s: [\$sum \$group/v1]}]]', false, true},
	// cx pivots [join] (cx-core-code#251): an inner join of the list to a lookup by key, then
	// grouped; and the left join, whose unmatched rows only the walker keeps
	FdCase{'join', '[?for [in \$r \$d] [join [{id: "id001", w: 10}, {id: "id002", w: 20}, {id: "id002", w: 30}] on [= \$r.id1 \$j.id] as=j] [= \$v1 \$r.v1] [= \$w \$j.w] [group-by \$r.id1] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1], w: [\$sum \$group/w]}]]', true, true},
	FdCase{'join-left', '[?for [in \$r \$d] [where [< \$r.v1 2]] [join [{id: "id001", w: 10}] on [= \$r.id1 \$j.id] as=j left=true] [yield (\$r.id1, \$r.v1, \$j)]]', true, true},
	// cx pivots [limit N per-group=true] (cx-core-code#252): the two largest v3 by id4 with their
	// running total and rank — the walker's answer on both sides
	FdCase{'per-group', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id4] [order-by \$v3 desc] [limit 2 per-group=true] [yield (\$key, \$v3, [\$running-sum \$group/v3], [\$rank])]]', true, true},
	// cx pivots [$median] / [$stddev] / [$percentile] (cx-core-code#259) as a group's aggregates
	FdCase{'col-stat', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id1] [yield {id1: \$key, m: [\$median \$group/v3], s: [\$stddev \$group/v3], sp: [\$stddev \$group/v3 {population: true}], p: [\$percentile 0.9 \$group/v3]}]]', true, true},
	// cx pivots [\$first] / [\$last] / [\$nth n] of a group's column (cx-core-code#260), in input
	// order and by another column
	FdCase{'group-pick', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id1] [yield {id1: \$key, f: [\$first \$group/v1], l: [\$last \$group/v1], n: [\$nth 3 \$group/v1], fb: [\$first \$group/v1 {by: \$group/v3}], lb: [\$last \$group/v1 {by: \$group/v3, desc: true}]}]]', true, true},
	// cx pivots computed group keys (cx-core-code#261): an expression key and a tuple mixing a
	// field with an expression, over the list (the grouped pass) and over the file's rows (the
	// CSV pass declines an expression key today: the walker's answer both sides)
	FdCase{'key-expr', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by ([% \$r.id4 7], \$r.id1)] [yield {k: \$key, s: [\$sum \$group/v1]}]]', true, true},
	// a bare \$key entry names its columns by the key's canonical text (id4_7, id1): the same
	// named record from the grouped pass and the walker
	FdCase{'key-name', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by ([% \$r.id4 7], \$r.id1)] [yield {\$key, s: [\$sum \$group/v1]}]]', true, true},
	FdCase{'key-expr-e2e', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [group-by [\$str:slice \$r.id3 9 10]] [yield [\$str:format "{}={}" (\$key, [\$sum \$group/v1])]]]', false, false},
	// cx pivots [\$union-all] / [\$union] as a grouped [?for]'s source (cx-core-code#264)
	FdCase{'union-all', '[?for [in \$r [\$union-all \$d \$d]] [= \$v1 \$r.v1] [group-by \$r.id1] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]', true, true},
	FdCase{'union', '[?for [in \$r [\$union \$d \$d]] [= \$v1 \$r.v1] [group-by \$r.id2] [yield {id2: \$key, n: \$count, s: [\$sum \$group/v1]}]]', true, true},
	// cx pivots [$describe] (cx-core-code#255): a group's int and float columns summarised
	FdCase{'describe', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id2] [yield {id2: \$key, d1: [\$describe \$group/v1], d3: [\$describe \$group/v3 {stats: (:count, :sum, :median)}]}]]', true, true},
	// over the file's rows: the end-to-end form, and the walker's answer when the pass declines
	FdCase{'having-e2e', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [group-by \$r.id1] [having [> \$count 60]] [yield [\$str:format "{}={}" (\$key, [\$sum \$group/v1])]]]', false, true},
	FdCase{'e2e-q1', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [group-by \$r.id1] [yield [\$str:format "{}={}" (\$key, [\$sum \$group/v1])]]]', false, true},
	FdCase{'e2e-rep', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [= \$t \$r.id3] [group-by \$r.id2] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/v1], \$t, \$r.v3)]]', false, true},
	FdCase{'e2e-mean', '[?for [in \$r \$x] [= \$v1 [cast \$r.v1 :int]] [group-by \$r.id1] [yield [\$math:mean \$group/v1]]]', false, false},
]

// the cases the aggregate kernels answer (fused_agg.v); the other fused ones run the grouped pass
// (having-tuple: a [having] on the groups is the aggregate kernels' since cx-core-code#272's q18 lever;
// having: its [limit 10] after the [order-by] too, since cx-core-code#163's q10 lever)
const fd_agg_cases = ['q1', 'q2', 'q3', 'q4', 'q5', 'q6', 'q7', 'q8', 'q9', 'q10', 'ext', 'many',
	'ord-str', 'ord-desc', 'ord-agg', 'ord-many', 'ord-tuple', 'avg', 'having-tuple', 'having']

fn fd_program(path string, c FdCase) string {
	load := if c.list { fd_load } else { '' }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c.query}]"
}

// cx-core-code#301: the file runs under macOS's default soft limit of 256 open files — box-p's shell
// limit, where the corpus went red (an io:open failing with EMFILE after ~250 evaluations, each
// leaving its handle open: the walker does not close csv:rows' handle at the end, the fused load
// reads it with pread) — so the corpus answers the same whatever limit a box's shell carries.
const fd_nofile = u64(256)

fn testsuite_begin() {
	mut rl := C.rlimit{}
	assert C.getrlimit(int(C.RLIMIT_NOFILE), &rl) == 0
	rl.rlim_cur = fd_nofile
	assert C.setrlimit(int(C.RLIMIT_NOFILE), &rl) == 0, 'the soft open-file limit did not take 256'
}

// fd_eval answers the program on the walker or through the fused passes; the io handles its
// evaluation opened are closed after it (a program's handles end with the program, as the CLI's
// process does), so the corpus holds no descriptor across evaluations
fn fd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_walker_and_the_fused_passes_answer_byte_identically() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-differential-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_csv(fd_rows)) or { panic(err) }
	caps_set_all()
	// the CLI's default: the effects witness trace is off (a recorded trace keeps the walker)
	effects_trace_disable()
	for c in fd_cases {
		prog := fd_program(path, c)
		walk := fd_eval(prog, true)
		before := g_fused_runs
		before_agg := g_fused_agg_runs
		fused := fd_eval(prog, false)
		ran := g_fused_runs > before
		assert !walk.starts_with('ERR '), '${c.name}: ${walk}'
		assert walk == fused, '${c.name}: the fused answer differs from the walker\'s'
		assert ran == c.fused, '${c.name}: a fused pass ran: ${ran}'
		agg := g_fused_agg_runs > before_agg
		assert agg == (c.name in fd_agg_cases), '${c.name}: the aggregate kernels ran: ${agg}'
	}
}

// a cast that refuses, a quote the plain read leaves to the record reader (a doubled quote) and a
// short row leave the file's rows to the walker, whose answer both sides give; a plain quoted field
// (RFC 4180 §2: opens with the quote, closes before its delimiter, nothing to unescape) is read by
// the plain read since cx-core-data 9347d40 (https://github.com/cx-home/cx-private/issues/2047), so
// its file is the fused pass's, with the walker's answer
fn test_the_rows_a_fused_pass_declines_are_the_walkers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-declines-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	effects_trace_disable()
	base := fd_csv(200)
	mut lines := base.split('\n')
	variants := {
		'refusing-cast': 'id001,id002,id0000000003,4,5,6,seven,8,9.5'
		'doubled-quote': 'id001,"id""002",id0000000003,4,5,6,7,8,9.5'
		'short-row':     'id001,id002,id0000000003,4,5,6,7'
	}
	for name, bad in variants {
		mut ls := lines.clone()
		ls.insert(150, bad)
		path := os.join_path(dir, '${name}.csv')
		os.write_file(path, ls.join('\n')) or { panic(err) }
		for c in fd_cases.filter(it.name in ['e2e-q1', 'e2e-rep']) {
			prog := fd_program(path, c)
			walk := fd_eval(prog, true)
			before := g_fused_runs
			fused := fd_eval(prog, false)
			assert walk == fused, '${name} ${c.name}: the answers differ'
			assert g_fused_runs == before, '${name} ${c.name}: a fused pass answered a declined file'
		}
	}
	mut qs := lines.clone()
	qs.insert(150, 'id001,"id002",id0000000003,4,5,6,7,8,9.5')
	qpath := os.join_path(dir, 'quoted.csv')
	os.write_file(qpath, qs.join('\n')) or { panic(err) }
	for c in fd_cases.filter(it.name in ['e2e-q1', 'e2e-rep']) {
		prog := fd_program(qpath, c)
		walk := fd_eval(prog, true)
		before := g_fused_runs
		fused := fd_eval(prog, false)
		assert walk == fused, 'quoted ${c.name}: the answers differ'
		assert g_fused_runs > before, 'quoted ${c.name}: no fused pass answered a plain quoted field'
	}
}

// fd_sales_csv is a csv-aggregate-shaped file (cx-examples workloads/csv-aggregate): a sale's
// region, sku and payment method as text, its quantity an int, and its price a decimal written at
// scales 0, 1 and 2, from a fixed linear congruential sequence.
fn fd_sales_csv(rows int) string {
	regions := ['north', 'south', 'east', 'west', 'central']
	methods := ['card', 'cash', 'invoice', 'wire']
	mut sb := []string{cap: rows + 1}
	sb << 'id,date,region,sku,qty,price,method'
	mut x := u64(777)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for k in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		cents := r[3] % 5000 + 1
		price := match r[4] % 3 {
			0 { '${cents / 100}' }
			1 { '${cents / 10}.${cents % 10}' }
			else { '${cents / 100}.${cents % 100:02}' }
		}
		sb << '${i + 1},2026-${r[0] % 12 + 1:02}-${r[1] % 28 + 1:02},${regions[r[0] % 5]},SKU-${r[1] % 300:05},${r[2] % 40 + 1},${price},${methods[r[2] % 4]}'
	}
	return sb.join('\n') + '\n'
}

// the csv-aggregate shapes over a sales file's rows (cx-core-data#77): a tuple key, a decimal cast,
// an int times a decimal, sums of ints and of decimals, the rest's order-by and representatives
const fd_sales_cases = [
	FdCase{'sales-agg', '[?for [in \$s \$x] [= \$qty [cast \$s.qty :int]] [= \$amount [* \$qty [cast \$s.price :decimal]]] [group-by (\$s.region, \$s.method)] [order-by \$key] [yield [\$str:format "{}/{}={} {} {}" ([\$nth \$key 1], [\$nth \$key 2], \$count, [\$sum \$group/qty], [\$sum \$group/amount])]]]', false, true},
	FdCase{'sales-dec', '[?for [in \$s \$x] [= \$p [cast \$s.price :decimal]] [group-by \$s.region] [yield (\$key, \$count, [\$sum \$group/p])]]', false, true},
	FdCase{'sales-dec-first', '[?for [in \$s \$x] [= \$q [cast \$s.qty :int]] [= \$a [* [cast \$s.price :decimal] \$q]] [group-by \$s.method] [yield {m: \$key, a: [\$sum \$group/a], q: [\$sum \$group/q]}]]', false, true},
	FdCase{'sales-key3', '[?for [in \$s \$x] [= \$q [cast \$s.qty :int]] [group-by (\$s.region, \$s.sku, \$s.method)] [yield {k: \$key, n: \$count, q: [\$sum \$group/q]}]]', false, true},
	FdCase{'sales-rep', '[?for [in \$s \$x] [= \$qty [cast \$s.qty :int]] [= \$amount [* \$qty [cast \$s.price :decimal]]] [group-by (\$s.method, \$s.region)] [where [> \$count 3]] [yield (\$key, \$qty, \$amount, \$s.date, [\$sum \$group/amount])]]', false, true},
	// the walker's: a mean is no sum, and an int times an int is not a decimal kernel
	FdCase{'sales-mean', '[?for [in \$s \$x] [= \$p [cast \$s.price :decimal]] [group-by \$s.region] [yield [\$math:mean \$group/p]]]', false, false},
	FdCase{'sales-int-mul', '[?for [in \$s \$x] [= \$q [cast \$s.qty :int]] [= \$d [* \$q \$q]] [group-by \$s.region] [yield [\$sum \$group/d]]]', false, false},
]

fn test_the_csv_aggregate_shapes_run_fused_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sales-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	effects_trace_disable()
	// several pieces on several cores (the pass's bound: fused_reader_piece), and one piece
	for rows in [40000, 300] {
		path := os.join_path(dir, 'sales-${rows}.csv')
		os.write_file(path, fd_sales_csv(rows)) or { panic(err) }
		for c in fd_sales_cases {
			prog := fd_program(path, c)
			walk := fd_eval(prog, true)
			before := g_fused_runs
			fused := fd_eval(prog, false)
			assert !walk.starts_with('ERR '), '${c.name}: ${walk}'
			assert walk == fused, '${rows} ${c.name}: the fused answer differs from the walker\'s'
			assert (g_fused_runs > before) == c.fused, '${rows} ${c.name}: a fused pass ran: ${g_fused_runs > before}'
			if c.name == 'sales-agg' {
				// its plan record (cx:plan-report, columnar.md §5.8) names each clause's kernel
				pr := g_plan_runs.last()
				assert pr.fused && pr.source == 'rows'
				assert pr.clauses.map('${it.ran}:${it.kernel}') == ['kernel:scan', 'kernel:cast-int',
					'kernel:mul', 'kernel:hash-group', 'row-kernel:', 'row-kernel:']
				assert pr.columns == ['region', 'qty', 'price', 'method']
				// a file under fused_one_core_bytes read on one core (cx-private#1978; columnar.md §4.6)
				assert pr.cores == fused_file_cores(1), '${rows} rows read on ${pr.cores} cores'
				assert fused_workers_env > 0 || pr.cores == 1
			}
		}
	}
	// a price the decimal cast refuses, and one whose amount leaves the fixed point's 18 digits:
	// the walker answers the file
	mut lines := fd_sales_csv(2000).split('\n')
	// (the second: forty times an 18-digit price is past u64, so the product leaves the lane)
	variants := {
		'refusing-decimal': ['9001,2026-01-01,east,SKU-00001,3,1.2.3,cash', 'sales-agg sales-dec']
		'past-the-lane':    ['9001,2026-01-01,east,SKU-00001,40,99999999999999999.5,cash', 'sales-agg']
	}
	for name, v in variants {
		mut ls := lines.clone()
		ls.insert(1500, v[0])
		path := os.join_path(dir, '${name}.csv')
		os.write_file(path, ls.join('\n')) or { panic(err) }
		for c in fd_sales_cases.filter(it.name in v[1].split(' ')) {
			prog := fd_program(path, c)
			walk := fd_eval(prog, true)
			before := g_fused_runs
			fused := fd_eval(prog, false)
			assert walk == fused, '${name} ${c.name}: the answers differ'
			assert g_fused_runs == before, '${name} ${c.name}: a fused pass answered a declined file'
		}
	}
}

// columnar.md §4.6: the pass's budget is 512 KiB, or 1/256 of the bytes it reads when that is more;
// each of t cores reads pieces of budget / (2t) bytes and never less than 64 KiB, so the pass reads
// on at most budget / 128 KiB cores — 4 up to a file of 128 MiB, one more for each further 32 MiB —
// and its pieces and their chunks stay within the budget at any core count: fewer cores before more
// memory
fn test_a_readers_pass_is_bounded_in_all_not_per_core() {
	kib := i64(1024)
	mib := 1024 * kib
	assert fused_reader_budget_for(0) == 512 * kib
	assert fused_reader_budget_for(128 * mib) == 512 * kib
	assert fused_reader_budget_for(160 * mib) == 640 * kib
	assert fused_reader_budget_for(486_000_000) == 486_000_000 / 256
	for span in [i64(0), 1, 100 * mib, 128 * mib - 1, 128 * mib, 160 * mib - 1, 160 * mib, 486_000_000,
		509_181_111, 4096 * mib] {
		budget := fused_reader_budget_for(span)
		assert budget >= 512 * kib && budget >= span / 256 && (budget == 512 * kib || budget == span / 256)
		most := int(budget / (128 * kib))
		for t in 1 .. 65 {
			cores := fused_reader_cores(t, budget)
			piece := fused_reader_piece(t, budget)
			assert cores == if t < most { t } else { most }, '${span} bytes, ${t} free: ${cores} cores'
			assert piece >= 64 * kib, '${span} bytes, ${t} cores: a piece of ${piece} bytes'
			assert i64(cores) * 2 * i64(piece) <= budget, '${span} bytes, ${t} cores: ${cores} x 2 x ${piece}'
		}
	}
	assert fused_reader_cores(64, fused_reader_budget_for(128 * mib)) == 4
	assert fused_reader_cores(64, fused_reader_budget_for(160 * mib - 1)) == 4
	assert fused_reader_cores(64, fused_reader_budget_for(160 * mib)) == 5
	assert fused_reader_cores(64, fused_reader_budget_for(486_000_000)) == 14
	assert fused_reader_cores(1, fused_reader_budget_for(4096 * mib)) == 1
}

// cx-private#1978 (CSV-1978 (b)): a file under fused_one_core_bytes reads on one core — each extra
// reader thread's resident span caches were the csv-aggregate row's excess over Python's peak —
// and a count set explicitly is kept whatever the size, within the span's budget; from 128 MiB the
// pass reads on the cores that budget holds (columnar.md §4.6, cx-core-data#77)
fn test_a_file_under_the_one_core_bound_reads_on_one_core() {
	assert g_fused_workers == 0
	w := fused_workers(max_int)
	at := fn [w] (span i64) int {
		return fused_reader_cores(w, fused_reader_budget_for(span))
	}
	small := if fused_workers_env > 0 { at(0) } else { 1 }
	assert fused_file_cores(0) == small
	assert fused_file_cores(1) == small
	assert fused_file_cores(fused_one_core_bytes - 1) == small
	assert fused_file_cores(fused_one_core_bytes) == at(fused_one_core_bytes)
	assert at(fused_one_core_bytes) == if w < 4 { w } else { 4 }
	assert fused_file_cores(486_000_000) == if w < 14 { w } else { 14 }
	assert fused_file_cores(fused_one_core_bytes * 8) == if w < 32 { w } else { 32 }
	g_fused_workers = 3
	defer {
		g_fused_workers = 0
	}
	assert fused_file_cores(1) == 3
	assert fused_file_cores(fused_one_core_bytes - 1) == 3
	assert fused_file_cores(fused_one_core_bytes) == 3
	g_fused_workers = 28
	assert fused_file_cores(1) == 4
	assert fused_file_cores(fused_one_core_bytes) == 4
	assert fused_file_cores(486_000_000) == 14
	assert fused_file_cores(509_181_111) == 15
}

// cx-core-code#210: the aggregate kernels' stddev is $math:stddev's — the sum, the mean, then the
// squared deviations summed one rounding at a time (no fused multiply-add). A group of four floats
// whose contracted sum rounds one unit lower, and filler rows past fused_min_rows.
fn test_the_kernels_stddev_is_math_stddev_to_the_last_digit() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-stddev-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	effects_trace_disable()
	mut rows := ['id,v', 'g,60.116510', 'g,90.426320', 'g,35.675060', 'g,85.404260']
	for i in 0 .. 70 {
		rows << 'h,${i}.25'
	}
	path := os.join_path(dir, 'sd.csv')
	os.write_file(path, rows.join('\n') + '\n') or { panic(err) }
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id: \$r.id, v: [cast \$r.v :float]}]]]\n  [?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.id] [yield {id: \$key, sd: [\$math:stddev \$group/v]}]]]"
	walk := fd_eval(prog, true)
	before := g_fused_agg_runs
	fused := fd_eval(prog, false)
	assert g_fused_agg_runs > before, 'the aggregate kernels did not run'
	assert walk.contains('sd: 2.5251162104070083e1'), walk
	assert walk == fused, 'the kernels\' stddev differs from \$math:stddev:\n${walk}\n${fused}'
}

// the join side: an H2O join-shaped small table (id1 int, id4 text, v2 float)
fn fd_side_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id1,id4,v2'
	for i in 0 .. rows {
		sb << '${i % 120 + 1},id${(i * 7) % 90 + 1:03},${f64(i) * 0.5:.2f}'
	}
	return sb.join('\n') + '\n'
}

const fd_join_load = "[= \$d [?for [in \$r \$x] [yield {id1: [cast \$r.id4 :int], id2: \$r.id2, id4: \$r.id1, v1: [cast \$r.v1 :int]}]]] [= \$s [?for [in \$r \$y] [yield {id1: [cast \$r.id1 :int], id4: \$r.id4, v2: [cast \$r.v2 :float]}]]]"

fn test_a_join_answers_as_the_walkers_nested_walk() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	xp := os.join_path(dir, 'x.csv')
	yp := os.join_path(dir, 'y.csv')
	os.write_file(xp, fd_csv(3000)) or { panic(err) }
	os.write_file(yp, fd_side_csv(300)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	joins := {
		'int-key-kernel':  '[?for [in \$a \$d] [in \$b \$s] [where [= \$a.id1 \$b.id1]] [yield {id1: \$a.id1, id2: \$a.id2, v1: \$a.v1, id4: \$b.id4, v2: \$b.v2}]]'
		'text-key-kernel': '[?for [in \$a \$d] [in \$b \$s] [where [= \$b.id4 \$a.id4]] [yield {k: \$a.id4, v: \$b.v2}]]'
		'int-key-walker':  '[?for [in \$a \$d] [in \$b \$s] [where [= \$a.id1 \$b.id1]] [yield [+ \$a.v1 \$b.v2]]]'
		'join-int-inner':  '[\$join \$d \$s {on: "id1"}]'
		'join-int-left':   '[\$join \$d \$s {on: "id1", type: :left}]'
		'join-text-right': '[\$join \$d \$s {on: "id4", type: :right}]'
		'join-text-full':  '[\$join \$d \$s {on: "id4", type: :full}]'
		// cx-core-code#164: as: :records of :inner, :left, :semi and :anti, the columns gathered
		'records-int-inner': '[\$join \$d \$s {on: "id1", as: :records}]'
		'records-text-inner': '[\$join \$d \$s {on: "id4", as: :records, suffix: "_s"}]'
		'records-int-semi': '[\$join \$d \$s {on: "id1", type: :semi, as: :records}]'
		'records-text-anti': '[\$join \$d \$s {on: "id4", type: :anti, as: :records}]'
		'records-int-left': '[\$join \$d \$s {on: "id1", type: :left, as: :records}]'
		// a :left join whose left rows id091 .. id100 have no match: their records are the left
		// record alone, after the matched ones (the right fields absent, not null)
		'records-text-left': '[\$join \$d \$s {on: "id4", type: :left, as: :records}]'
	}
	for name, q in joins {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${xp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      ${fd_join_load}\n  ${q}]"
		walk := fd_eval(prog, true)
		before := g_fused_runs
		fused := fd_eval(prog, false)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk == fused, '${name}: the fused join differs from the walker\'s'
		assert g_fused_runs > before, '${name}: the fused join did not run'
	}
}

// cx-core-code#168: `[$table:agg $group/X :mean {nulls: :skip}]` in a grouped yield runs in the
// aggregate kernels over a column with null cells (table.md §2.3: the mean of the cells that are
// not null; columnar.md §6.6) and answers the walker's bytes — an int and a float column, few
// groups (the range pass) and 5,000 over 70,000 rows in two chunks (the partitioned pass). A
// group of nulls only, a mean that keeps the nulls and another option leave the walker's answer.
fn test_a_skip_null_mean_by_group_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-skipmean-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	rows := 70000
	mut sb := []string{cap: rows + 1}
	sb << 'g,k,h,c,v,w'
	mut x := u64(777)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		x = x * 6364136223846793005 + 1442695040888963407
		q := x >> 33 // the null draws, apart from the keys and values
		vnull := q % 20 == 3
		wnull := (q / 20) % 20 == 7
		v := if vnull { '' } else { '${r % 1000}' }
		w := if wnull { '' } else { '${f64(r % 1000003) / 7.0:.6f}' }
		h := if vnull { 'n' } else { 'h${r % 3}' }
		sb << 'id${r % 100:03},${i % 5000},${h},${r % 17},${v},${w}'
	}
	path := os.join_path(dir, 'skip.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := "[= \$d [?for [in \$r \$x] [yield {g: \$r.g, k: [cast \$r.k :int], h: \$r.h, c: [cast \$r.c :int], v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [?if [= \$r.w ''] [then null] [else [cast \$r.w :float]]]}]]]"
	cases := {
		'skip-int':     ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/v :mean {nulls: :skip}]}]]', 'agg']
		'skip-float':   ['[?for [in \$r \$d] [= \$w \$r.w] [= \$c \$r.c] [group-by \$r.g] [yield {g: \$key, n: \$count, s: [\$sum \$group/c], m: [\$table:agg \$group/w :mean {nulls: :skip}]}]]', 'agg']
		'skip-many':    ['[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.k] [yield {k: \$key, mv: [\$table:agg \$group/v :mean {nulls: :skip}], mw: [\$table:agg \$group/w :mean {nulls: :skip}]}]]', 'agg']
		'keep-clean':   ['[?for [in \$r \$d] [= \$c \$r.c] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/c :mean {nulls: :keep}], a: [\$table:agg \$group/c :mean]}]]', 'agg']
		'skip-allnull': ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.h] [yield {h: \$key, m: [\$table:agg \$group/v :mean {nulls: :skip}]}]]', '']
		'keep-nulls':   ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/v :mean]}]]', '']
		// cx-core-code#263: \$max leaves null cells out too, so the kernels answer this one
		'mixed':        ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/v :mean {nulls: :skip}], x: [\$max \$group/v]}]]', 'agg']
		'other-agg':    ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/v :sum {nulls: :skip}]}]]', '']
	}
	for name, c in cases {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c[0]}]"
		walk := fd_eval(prog, true)
		before := g_fused_agg_runs
		fused := fd_eval(prog, false)
		agg := g_fused_agg_runs > before
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		assert agg == (c[1] == 'agg'), '${name}: the aggregate kernels ran: ${agg}'
		if name in ['skip-int', 'skip-many', 'keep-clean'] {
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
		}
	}
}

// cx-core-code#168 / cx-platform-store#30: a mean of an int column folds as the int sum over the
// cells it reads, with no per-group layout of the column, while every prefix of the walker's float
// left fold is an int within ±2^53 (each step exact, so the fold is the sum); a column whose
// prefixes pass 2^53 leaves the walker's answer. Few groups (the range pass) and 5,000 (the
// partitioned pass), with null cells skipped and kept.
fn test_an_int_mean_is_the_int_sum_while_the_float_fold_is_exact() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-imean-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	big := i64(1) << 52
	mut sb := ['g,k,s,b']
	mut x := u64(4321)
	for i in 0 .. 70000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		s := if r % 13 == 2 { '' } else { '${i64(r % 200001) - 100000}' }
		sb << 'id${r % 100:03},${i % 5000},${s},${big + i64(r % 1000)}'
	}
	path := os.join_path(dir, 'imean.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := "[= \$d [?for [in \$r \$x] [yield {g: \$r.g, k: [cast \$r.k :int], s: [?if [= \$r.s ''] [then null] [else [cast \$r.s :int]]], b: [cast \$r.b :int]}]]]"
	cases := {
		'skip-few':  ['[?for [in \$r \$d] [= \$s \$r.s] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/s :mean {nulls: :skip}]}]]', 'agg']
		'skip-many': ['[?for [in \$r \$d] [= \$s \$r.s] [group-by \$r.k] [yield {k: \$key, m: [\$table:agg \$group/s :mean {nulls: :skip}]}]]', 'agg']
		'keep-few':  ['[?for [in \$r \$d] [= \$s \$r.s] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/s :mean]}]]', '']
		'big-few':   ['[?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.g] [yield {g: \$key, m: [\$table:agg \$group/b :mean]}]]', '']
		'big-many':  ['[?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, m: [\$table:agg \$group/b :mean]}]]', '']
	}
	for name, c in cases {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c[0]}]"
		walk := fd_eval(prog, true)
		before := g_fused_agg_runs
		fused := fd_eval(prog, false)
		agg := g_fused_agg_runs > before
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		assert agg == (c[1] == 'agg'), '${name}: the aggregate kernels ran: ${agg}'
		if c[1] == 'agg' {
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
		}
	}
}

// cx-core-code#168: a comprehension that loads a CSV file's rows as records of fields, casts and
// empty-as-null casts reads the file into columns (fused_load_*.v) and answers the walker's bytes:
// the loaded list itself, the row's fill / drop-missing / skip-null mean over it, and a list of
// 70,000 rows (two chunks), loaded on one thread and on several byte ranges. A cast that refuses,
// a doubled quote, a short row, another field expression and a nullable field that is not a cast
// leave the load to the reader's builder walk; a plain quoted field is the load's (cx-core-data
// 9347d40, https://github.com/cx-home/cx-private/issues/2047).
fn test_a_csv_load_into_columns_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-load-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut sb := ['g,t,v,w']
	mut x := u64(4242)
	for i in 0 .. 70000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		v := if r % 20 == 3 { '' } else { '${i64(r % 2001) - 1000}' }
		w := if (r / 20) % 20 == 7 { '' } else { '${f64(r % 1000003) / 7.0:.6f}' }
		sb << 'id${r % 100:03},${i},${v},${w}'
	}
	// floats off the plain decimal fast path, and its edges: an exponent, more than 15 digits, a
	// sign, a bare point at either end, a negative zero, leading zeros
	for i, w in ['1e3', '-2.5E-3', '123456789012345678.5', '0.1000000000000000055511151231257827',
		'+3.25', '.5', '5.', '-0.0', '007.125', '999999999999999', '9999999999999999'] {
		sb << 'id007,${70000 + i},${i},${w}'
	}
	base := sb.join('\n') + '\n'
	files := {
		'plain':   base
		'refuses': base.replace(',12345,', ',12x45,')
		'quoted':  base.replace(',99,', ',"99",')
		'doubled': base.replace('\nid099,', '\n"id""099",')
		'short':   base + 'id001,70000\n'
	}
	caps_set_all()
	effects_trace_disable()
	load := "[= \$d [?for [in \$r \$x] [yield {g: \$r.g, t: [cast \$r.t :int], v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [?if [= \$r.w ''] [then null] [else [cast \$r.w :float]]]}]]]"
	queries := {
		'list': '\$d'
		'row':  '[?let [= \$f [\$table:fill \$d {columns: ["v"], with: :forward}]] [= \$k [\$table:drop-missing \$f {columns: ["w"]}]] [?for [in \$r \$k] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.g] [yield {g: \$key, v: [\$table:agg \$group/v :mean {nulls: :skip}], w: [\$table:agg \$group/w :mean {nulls: :skip}]}]]]'
	}
	// on one thread, and on 4 and 7 byte ranges (columnar.md §4.4): each range's builder reads its
	// own dictionary of g, in its own first-appearance order, and the list's chunks read one
	// dictionary after the load, which the aggregate kernels require (fused_agg.v)
	for workers in [0, 4, 7] {
		g_fused_workers = workers
		for fname, body in files {
			path := os.join_path(dir, '${fname}.csv')
			os.write_file(path, body) or { panic(err) }
			for qname, q in queries {
				prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/table' as=table]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${q}]"
				walk := fd_eval(prog, true)
				before := g_fused_load_runs
				abefore := g_fused_agg_runs
				fused := fd_eval(prog, false)
				ran := g_fused_load_runs > before
				assert walk == fused, '${fname} ${qname} on ${workers} ranges: the load answers differently from the walker'
				assert ran == (fname in ['plain', 'quoted']), '${fname} ${qname} on ${workers} ranges: the load pass ran: ${ran}'
				if ran && qname == 'row' {
					assert g_fused_agg_runs > abefore, '${fname} on ${workers} ranges: the aggregate kernels refused the loaded list'
				}
			}
		}
	}
	g_fused_workers = 0
	// other yields: a computed field, a nullable field that is not a cast, a filter clause
	path := os.join_path(dir, 'plain.csv')
	for y in ['{g: \$r.g, t: [+ [cast \$r.t :int] 1]}', "{v: [?if [= \$r.v ''] [then 0] [else [cast \$r.v :int]]]}",
		"{v: [?if [= \$r.w ''] [then null] [else [cast \$r.v :int]]]}"] {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n  [?for [in \$r \$x] [yield ${y}]]]"
		walk := fd_eval(prog, true)
		before := g_fused_load_runs
		fused := fd_eval(prog, false)
		assert walk == fused, '${y}: the answers differ'
		assert g_fused_load_runs == before, '${y}: the load pass answered a yield outside its shape'
	}
}

// cx-core-data#83 row 4 (csv.md §3.1 rows-with-schema; columnar.md §4.4): a load of the rows of
// csv:rows-with-schema reads the file into columns and answers the walker's bytes — an int column
// with missing values, five-digit text with leading zeros under a pattern, a day in two patterns
// read as ISO, an undeclared column as text — on one thread and on 4 and 7 byte ranges, a list of
// 70,000 rows (two chunks). A field outside its form (an int that is not one, a five-digit field
// of four digits, a day that is no real day, an empty int field without missing: null) leaves the
// load to the walker, whose answer is the rows before it and that row's [err]; a doubled quote
// leaves it to the walker too, and a plain quoted field is the load's (cx-core-data 9347d40,
// https://github.com/cx-home/cx-private/issues/2047).
fn test_a_schema_load_into_columns_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-schema-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut sb := ['id,n,zip,d,note']
	mut x := u64(8383)
	for i in 0 .. 70000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		n := if r % 10 == 3 { '' } else { '${i64(r % 4611686018427387) * 1000 + 9007199254740993}' }
		zip := if r % 10 < 3 { '0${r % 10000:04}' } else { '${10000 + r % 90000}' }
		y := 1990 + int(r % 41)
		m := 1 + int((r / 41) % 12)
		dd := 1 + int((r / 492) % 28)
		d := if (r / 7) % 2 == 0 { '${y:04}-${m:02}-${dd:02}' } else { '${m:02}/${dd:02}/${y:04}' }
		sb << '${i + 1},${n},${zip},${d},k${r % 7}'
	}
	base := sb.join('\n') + '\n'
	files := {
		'plain':   base
		'int':     base.replace('\n40000,', '\n40000,12x')
		'zip':     base.replace('\n50001,', '\n50001,1,7101,2021-01-01,z\n50001x,')
		'day':     base.replace('\n60001,', '\n60001,1,00071,02/30/2021,z\n60001x,')
		'quoted':  base.replace(',k3\n', ',"k3"\n')
		'doubled': base.replace(',k3\n', ',"k""3"\n')
	}
	schema := '{id: :int, n: {type: :int, missing: null}, zip: {type: :string, pattern: "[0-9]{5}"}, d: {type: :date, formats: ("yyyy-MM-dd", "MM/dd/yyyy")}}'
	strict := '{id: :int, n: :int}'
	caps_set_all()
	effects_trace_disable()
	for workers in [0, 4, 7] {
		g_fused_workers = workers
		for fname, body in files {
			path := os.join_path(dir, '${fname}.csv')
			os.write_file(path, body) or { panic(err) }
			for sname, sc in {
				'schema': schema
				'strict': strict
			} {
				prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows-with-schema [\$io:open '${path}' \"r\"] ${sc}]]\n  [?for [in \$r \$x] [yield \$r]]]"
				walk := fd_eval(prog, true)
				before := g_fused_load_runs
				fused := fd_eval(prog, false)
				ran := g_fused_load_runs > before
				assert walk == fused, '${fname} ${sname} on ${workers} ranges: the load answers differently from the walker'
				want := sname == 'schema' && fname in ['plain', 'quoted']
				assert ran == want, '${fname} ${sname} on ${workers} ranges: the load pass ran: ${ran}'
				if fname !in ['plain', 'quoted', 'doubled'] || sname == 'strict' {
					assert walk.contains('CXER1504'), '${fname} ${sname}: the walk did not end at the row outside the shape'
				}
			}
		}
	}
	g_fused_workers = 0
}

// cx pivots typed loading (cx-core-code#253): rows read with [$csv:rows HANDLE {types: …}] (a map of
// column to type, and :infer) feed a grouped comprehension as the same rows cast by hand do — the
// walker and the fused passes give one answer, and the fused grouped pass runs over the typed rows
// as over the cast ones.
fn test_typed_csv_rows_feed_the_fused_passes_as_cast_rows_do() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-typed-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_csv(fd_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	query := '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id1] [yield {k: \$key, n: \$count, s1: [\$sum \$group/v1], s3: [\$sum \$group/v3]}]]'
	loads := {
		'cast':  "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :decimal]}]]]"
		'types': "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"] {types: {v1: :int, v3: :decimal}}]] [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: \$r.v1, v3: \$r.v3}]]]"
		'infer': "[= \$x [\$csv:rows [\$io:open '${path}' \"r\"] {types: :infer}]] [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, v1: \$r.v1, v3: \$r.v3}]]]"
	}
	mut answers := []string{}
	for name, load in loads {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let ${load}\n  ${query}]"
		walk := fd_eval(prog, true)
		before := g_fused_runs
		fused := fd_eval(prog, false)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		assert g_fused_runs > before, '${name}: no fused pass ran over the loaded rows'
		answers << walk
	}
	assert answers[1] == answers[0], 'the typed rows answer differently from the rows cast by hand'
	assert answers[2] == answers[0], 'the inferred rows answer differently from the rows cast by hand'
}

// cx-core-code#168, columnar.md §4.4: a field the program only casts is parsed from the text where
// it lies, and only the fields read as text are built as text columns. The load answers the
// walker's bytes when every field is a cast (no field read as text), when one column is read both
// as text and as a cast (the load keeps one column: no record shape is built), with the
// fields in another order than the header's and a column dropped, and when a piece's rows make
// more than one chunk: long lines first size the pieces, then short lines put about 140,000 rows
// in one piece (chunks of chunk_rows_max rows) — on one thread and on three byte ranges.
fn test_a_cast_field_is_parsed_from_the_text_where_it_lies() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cells-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut sb := ['pad,a,b']
	pad := 'x'.repeat(200)
	for i in 0 .. 141000 {
		p := if i < 1000 { pad } else { '' }
		b := if i % 9 == 4 { '' } else { '${i % 13}.5' }
		sb << '${p},${i % 1000},${b}'
	}
	path := os.join_path(dir, 'cells.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for y in [
		"{b: [?if [= \$r.b ''] [then null] [else [cast \$r.b :float]]], a: [cast \$r.a :int]}",
		'{a: \$r.a, n: [cast \$r.a :int]}',
	] {
		for workers in [0, 3] {
			g_fused_workers = workers
			prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n  [?for [in \$r \$x] [yield ${y}]]]"
			walk := fd_eval(prog, true)
			before := g_fused_load_runs
			fused := fd_eval(prog, false)
			assert g_fused_load_runs > before, '${y} on ${workers} ranges: the load pass did not run'
			assert walk == fused, '${y} on ${workers} ranges: the load answers differently from the walker'
		}
	}
	g_fused_workers = 0
}

// cx-core-code#164 (similar.md §5.1; columnar.md §5.4, §4.2): an :inner records join of two
// shaped record lists on one field answers its records as the two lists' columns gathered at the
// matches — no map per match and none per input row (the twin a list's reader of `items` builds).
// So the join costs the program a few bytes a cell of its answer: its allocation, less the same
// program's that answers the two lists' lengths instead, is under 16 bytes a cell (a gathered
// cell is 8: an int, a float or a dictionary index), where a map per match was over 40 a cell.
fn test_a_records_join_allocates_its_columns_not_a_map_per_match() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-alloc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	xp := os.join_path(dir, 'x.csv')
	yp := os.join_path(dir, 'y.csv')
	os.write_file(xp, fd_csv(20000)) or { panic(err) }
	os.write_file(yp, fd_side_csv(120)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${xp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      ${fd_join_load}\n"
	join := head + '      [= \$j [\$join \$d \$s {on: "id1", as: :records}]]\n  ([\$count \$d], [\$count \$s], [\$count \$j])]'
	base := head + '  ([\$count \$d], [\$count \$s], 0)]'
	fd_eval(base, false) // warm: the program's own first-run costs
	a0 := gc_total_allocated()
	b := fd_eval(base, false)
	a1 := gc_total_allocated()
	j := fd_eval(join, false)
	a2 := gc_total_allocated()
	assert !j.starts_with('ERR '), j
	matches := j.all_after_last(',').trim(' )]\n').int()
	cells := u64(matches) * 6 // id1, id2, id4, v1 of $d; id4_right, v2 of $s
	cost := (a2 - a1) - (a1 - a0)
	println('records join: ${b.trim_space()} -> ${j.trim_space()}: ${cost} bytes for ${matches} matches (${f64(cost) / f64(cells):.1f} a cell)')
	assert matches > 10000, j
	assert cost < 16 * cells, '${cost} bytes for ${cells} cells'
}

// cx-core-code#164 (columnar.md §5.4, §6.1): an :inner join answered `as: :records` gathers its
// answer's chunks on the workers, a contiguous run of chunks each; the list is the one-core
// gather's — the same records in the same order — whatever the worker count. 150,000 matches are
// three of the answer's chunks (chunk_rows_max 65,536).
fn test_a_records_join_gathers_its_chunks_on_the_workers_as_on_one() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-workers-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	xp := os.join_path(dir, 'x.csv')
	yp := os.join_path(dir, 'y.csv')
	os.write_file(xp, fd_csv(150000)) or { panic(err) }
	os.write_file(yp, fd_side_csv(120)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${xp}' \"r\"]]]\n      [= \$y [\$csv:rows [\$io:open '${yp}' \"r\"]]]\n      ${fd_join_load}\n      [= \$j [\$join \$d \$s {on: \"id1\", as: :records}]]\n  ([\$count \$j], \$j)]"
	g_fused_workers = 1
	one := fd_eval(prog, false)
	assert !one.starts_with('ERR '), one
	assert one.starts_with('(150000,'), one.limit(80)
	for workers in [3, 7] {
		g_fused_workers = workers
		many := fd_eval(prog, false)
		assert many == one, 'on ${workers} workers the records join answers differently from one'
	}
}

// cx-core-data#83 row 1 (columnar.md §4.1, §4.3, §5.2, §5.3): exact money over a decimal column.
// `[cast $r.amt :decimal]` collects into a decimal128 column (the reader's builder); a field's
// column is read out of the list (`[?for [in $r $d] [yield $r.a]]`, fused_project.v) and summed on
// the column (`[$sum …]` of it), and a grouped `[$sum $group/a]` folds the column's mantissas at its
// scale (FlCol.fold_dec) — each answering the walker's bytes, on one thread and on four workers,
// over 70,000 rows (two chunks) of two-place amounts, negative, zero and past 2^53 cents. A file
// whose amounts are not of one scale, one with empty cells read as null, a decimal group key
// (`k`, the group number as a decimal: 50 keys, since a decimal key takes the walker's structural
// scan over every group per row — a key of every amount is rows x groups, hours at 70,000), and
// a cell past the fixed point leave the comprehension to the walker, whose answer both sides give.
fn test_a_decimal_column_sums_exactly_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-decimal-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := ['g,amt']
	mut x := u64(8383)
	for i in 0 .. 70000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		cents := i64(r % 20000001) - 10000000
		mag := if cents < 0 { -cents } else { cents }
		sign := if cents < 0 { '-' } else { '' }
		amt := if i % 997 == 5 {
			'0.00'
		} else if i % 1009 == 7 {
			'90071992547409.93'
		} else {
			'${sign}${mag / 100}.${mag % 100:02}'
		}
		sb << '${r % 50 + 1},${amt}'
	}
	base := sb.join('\n') + '\n'
	files := {
		'plain':     base
		'scales':    base.replace(',0.00\n', ',0.0\n')
		'nulls':     base.replace(',90071992547409.93\n', ',\n')
		'past-lane': base.replace(',0.00\n', ',123456789012345678901.5\n')
	}
	caps_set_all()
	effects_trace_disable()
	queries := {
		'list': '\$d'
		'proj': '[?for [in \$r \$d] [yield \$r.a]]'
		'tot':  '[\$sum [?for [in \$r \$d] [yield \$r.a]]]'
		'grp':  '[?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.g] [yield (\$key, [\$sum \$group/a])]]'
		'rest': '[?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.g] [yield (\$key, \$count, [\$max \$group/a], [\$min \$group/a])]]'
		'dkey': '[?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.k] [yield (\$key, \$count)]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for fname, body in files {
			path := os.join_path(dir, '${fname}.csv')
			os.write_file(path, body) or { panic(err) }
			nul := fname == 'nulls'
			cast := if nul {
				"[?if [= \$r.amt ''] [then null] [else [cast \$r.amt :decimal]]]"
			} else {
				'[cast \$r.amt :decimal]'
			}
			for qname, q in queries {
				// the load written over a binding, and with the reader's rows in place (m1.cx's form)
				for src in ['\$x', "[\$csv:rows [\$io:open '${path}' \"r\"]]"] {
					prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r ${src}] [yield {g: [cast \$r.g :int], a: ${cast}, k: [cast \$r.g :decimal]}]]]\n  ${q}]"
					walk := fd_eval(prog, true)
					before := g_fused_runs
					fused := fd_eval(prog, false)
					assert !walk.starts_with('ERR '), '${fname} ${qname}: ${walk.limit(200)}'
					assert walk == fused, '${fname} ${qname} ${src.limit(4)} on ${workers}: the answers differ'
					// a fused pass answers the projection, the sum and the groups of an all-present
					// decimal column of one scale; a decimal key is the walker's
					ran := g_fused_runs > before
					want := qname in ['proj', 'tot', 'grp', 'rest'] && fname == 'plain'
					assert ran == want, '${fname} ${qname} on ${workers}: a fused pass ran: ${ran}'
				}
			}
		}
	}
	// the exact total of the plain file, as the walker's fold answers it, is a decimal at two places
	path := os.join_path(dir, 'plain.csv')
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$d [?for [in \$r [\$csv:rows [\$io:open '${path}' \"r\"]]] [yield {g: [cast \$r.g :int], a: [cast \$r.amt :decimal]}]]]\n  [cast [\$sum [?for [in \$r \$d] [yield \$r.a]]] :string]]"
	total := fd_eval(prog, false)
	assert total.contains('.'), total
	assert total.split('.').last().trim('"\'').len == 2, total
	assert total == fd_eval(prog, true), 'the exact total differs from the walker\'s: ${total}'
}

// cx-core-data#83: an int column whose sum leaves the i64 answers the walker's overflow refusal
// through the call's own path (fused_project.v sum_column_of declines), on both sides.
fn test_a_column_sum_that_overflows_is_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-colsum-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut sb := ['v']
	for i in 0 .. 200 {
		sb << if i == 150 || i == 151 { '5000000000000000000' } else { '${i}' }
	}
	path := os.join_path(dir, 'o.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {v: [cast \$r.v :int]}]]]\n  [\$sum [?for [in \$r \$d] [yield \$r.v]]]]"
	walk := fd_eval(prog, true)
	fused := fd_eval(prog, false)
	assert walk.contains('CXER3000') || walk.contains('overflow'), walk.limit(200)
	assert walk == fused, 'the overflow answers differ: ${fused.limit(200)}'
}

// cx-core-data#83 row 4: a comprehension that runs compiled (compiled_for_of) over a shaped record
// list reads its records one at a time from the chunks' columns, as the walker does
// (columnar_list_walk; columnar.md §4.2) — the list's flat twin (every record as a map, kept on the
// list while it lives) is never built: it held ~230 MB of a 1e6-row list loaded under a schema
// until the list died, through a walk that kept no record. Each form answers as over the same
// records in a plain list: a filter, a projection, an [?enumerate] pair and a [?drop N] source.
fn test_a_compiled_comprehension_over_a_shaped_list_never_builds_its_twin() {
	if compiled_off_skip(@FN) {
		return
	}
	ch1 := cx.chunk_over(['g', 'v'], [cx.column_of_ints([i64(1), 2, 3]),
		cx.column_of_floats([0.5, 1.5, 2.5])], 3) or { panic('chunk 1') }
	ch2 := cx.chunk_over(['g', 'v'], [cx.column_of_ints([i64(4), 5]),
		cx.column_of_floats([3.5, 4.5])], 2) or { panic('chunk 2') }
	caps_set_all()
	effects_trace_disable()
	progs := [
		'[\$count [?for [in \$v \$x] [where false] [yield 1]]]',
		'[\$sum [?for [in \$v \$x] [where [> \$v.g 2]] [yield \$v.g]]]',
		'[?for [in \$v \$x] [where [> \$v.v 1]] [yield \$v.v]]',
		'[?for [in (\$i, \$v) [?enumerate \$x]] [where [> \$i 3]] [yield [+ \$i \$v.g]]]',
		'[?for [in \$v [?drop 2 \$x]] [yield \$v.g]]',
	]
	for name in [seq_marker_name, arr_marker_name] {
		l := cx.list_of_chunks([ch1, ch2])
		plain := cx.mk_element(cx.Element{
			name:  name
			items: l.records()
		})
		for src in progs {
			prog := cx.parse_program(src) or { panic(err) }
			mut answers := []string{}
			for x in [cx.mk_shaped_record_list(name, l), plain] {
				mut env := new_env()
				if isnil(env.scope) {
					env.scope = &Scope{}
				}
				env.bind_set('x', x)
				before := compiled_hosted_runs()
				sbefore := g_fused_sum_filter_runs
				got := eval(prog.body, mut env) or { panic('${src}: ${err}') }
				// compiled, or (a filtered [$sum] over the shaped list) summed on its columns (fused_sum_filter.v)
				assert compiled_hosted_runs() > before || g_fused_sum_filter_runs > sbefore, '${name} ${src}: the comprehension did not run compiled or on the columns'
				answers << got.str()
				if _ := x.shaped_record_list() {
					assert !x.shaped_list_twin_built(), '${name} ${src}: the compiled walk built the records-as-maps twin'
				}
			}
			assert answers[0] == answers[1], '${name} ${src}: the shaped list answers ${answers[0]}, the plain list ${answers[1]}'
		}
	}
}

// fd_wide_csv is fd_csv with id3 of `distinct` values (0: every row its own). A file of every row
// its own id3 leaves its dictionary in every chunk of every load range (cx-core-code#270 R1: a
// column that leaves its dictionary leaves it for its whole range), so the text key's own routes
// (the intern, its partitions and runs) read plain utf8 chunks; a file of 100,000 or 40,000 values
// over 140,000 rows keeps one dictionary (on 3 workers 2 B a row + 16 B an entry against 16 B a
// row) and its key folds by code (slice 2, g_fa_dict_runs).
fn fd_wide_csv(rows int, distinct int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id1,id2,id3,id4,id5,id6,v1,v2,v3'
	mut x := u64(424242)
	for _ in 0 .. rows {
		mut r := []u64{len: 9}
		for k in 0 .. 9 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		id3 := if distinct > 0 { r[2] % u64(distinct) + 1 } else { (u64(sb.len) * 2654435761) % 4294967291 }
		sb << 'id${r[0] % 100 + 1:03},id${r[1] % 100 + 1:03},id${id3:010},${
			r[3] % 100 + 1},${r[4] % 100 + 1},${r[5] % 2000 + 1},${r[6] % 5 + 1},${r[7] % 15 + 1},${f64(r[8] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

// cx-private#1957 (columnar.md §5.3, a text key interned): a text key of many distinct values —
// H2O q3's and q7's id3, a tuple key with it (q10's shape), an [order-by $key] [?str] report — is
// answered by the aggregate kernels, byte for byte as the walker answers, on 1, 3 and 7 workers.
// The file is 140,000 rows (three chunks) with 40,000 distinct id3 strings: the column leaves its
// dictionary after its first piece, so its chunks mix a dictionary and plain strings.
fn test_a_text_key_of_many_distinct_values_is_grouped_by_the_kernels_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-text-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
		FdCase{'tuple', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id3, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'ord-str', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id3] [order-by \$key desc] [yield [?str "{\$key}={[\$sum \$group/v1]}"]]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
		}
	}
}

// cx-private#1957 (columnar.md §5.6, the answer on the workers): an answer of many groups — more
// than one answer chunk (cx.chunk_rows_max groups) — is written by the workers, a contiguous range
// of its chunks each, joined in group order, byte for byte as the walker answers on 1, 3 and 7
// workers. H2O q10's shape (a six-part key, about one group per row) and q3's (id3 of many distinct
// values) over 140,000 rows: about 140,000 and 75,000 groups, so three and two answer chunks.
fn test_an_answer_of_many_chunks_is_written_by_the_workers_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-answer-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before_par := g_fa_answer_par_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			if workers == 1 {
				assert g_fa_answer_par_runs == before_par, '${c.name} on one worker: the answer was written on more than one'
			} else {
				assert g_fa_answer_par_runs > before_par, '${c.name} on ${workers} workers: the answer\'s chunks were written on one thread'
			}
		}
	}
}

// cx-private#1957 (columnar.md §5.3, the intern by hash partition): on more than one worker a text
// key part's rows are listed by their strings' hash partition and each worker codes one
// partition's strings in row order — no worker builds a map of its whole range's strings and no
// merge of the ranges' maps follows; equal strings still get equal codes and different strings
// different ones, so the groups are the walker's, byte for byte on 1, 3 and 7 workers. q3's id3
// (a value a row, plain strings) and q10's six-part key (id3 and two more text parts).
fn test_the_text_keys_strings_are_coded_by_hash_partition_as_the_walker_groups() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-intern-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before_par := g_fa_intern_part_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			if workers == 1 {
				assert g_fa_intern_part_runs == before_par, '${c.name} on one worker: the strings were partitioned'
			} else {
				assert g_fa_intern_part_runs > before_par, '${c.name} on ${workers} workers: the strings were not coded by hash partition'
			}
		}
	}
}

// cx-private#1957 (columnar.md §5.6, a one-part text key's partitions): when the comprehension
// groups by one text key that is interned on more than one worker and takes the partitioned pass,
// the groups are the intern's partitions — each partition's rows in row order, a row's group its
// string's local code — so no row is hashed or listed a second time and no group table is probed;
// the answers are the walker's, byte for byte, on 1, 3 and 7 workers. q3's and q7's id3 (a value a
// row, plain strings); q10's six-part key, packed into one code, takes its
// runs too (fused_agg_pack.v).
fn test_a_one_part_text_keys_groups_are_its_intern_partitions_as_the_walker_groups() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-intern-groups-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_part_intern_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			if workers == 1 {
				assert g_fa_part_intern_runs == before, '${c.name} on ${workers} workers: the groups were read from the intern partitions'
			} else {
				assert g_fa_part_intern_runs > before, '${c.name} on ${workers} workers: the groups were not read from the intern partitions'
			}
		}
	}
}

// cx-core-code#270 R1 (the dictionary case of the intern's files): id3 of 100,000 values over
// 140,000 rows keeps one dictionary in every chunk under the cost rule (on 3 workers 2 B a row and
// 16 B an entry against 16 B a row), so a one-part text key of it folds by its dictionary code
// (slice 2, g_fa_dict_runs) on 3 workers, and every answer is the walker's, byte for byte, on 1, 3
// and 7 workers; q10's six-part key with it: the walker's bytes.
fn test_a_text_key_that_keeps_its_dictionary_folds_by_code_as_the_walker_groups() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dict-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			druns := g_fa_dict_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			// on 3 workers a range is ~46,700 rows of ~37,300 values: the dictionary pays (2 B a
			// row + 16 B an entry against 16 B a row) and the key folds by its code; on 7 a range is
			// 20,000 rows of ~18,100 values, the dictionary does not pay there and the range leaves
			// it (the rule), so 7 workers read the walker's bytes only
			if workers == 3 && c.name != 'q10' {
				assert g_fa_dict_runs > druns, '${c.name} on ${workers} workers: the dictionary key did not fold by its code'
			}
		}
	}
}

// cx-core-code#169: the partitioned pass ranks its groups (each group's index in the answer, by
// its first row) in one step a group, whatever the worker count: a key of nearly one group a row
// (q10's six parts over 140,000 rows) on 7 workers takes at most a step a row, and its answer is
// the walker's. (The rank by one forward cursor per other partition took a step per group and
// other partition: six a group here, and 37 % of H2O q10's time at 1e7 rows, measure/native-epic-2-65.)
fn test_the_partitioned_pass_ranks_its_groups_in_a_step_a_group() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rank-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	c := FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true}
	prog := fd_program(path, c)
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	for workers in [3, 7] {
		g_fused_workers = workers
		before := g_fa_part_rank_steps
		fused := fd_eval(prog, false)
		assert fused == walk, 'q10 on ${workers} workers: the kernels\' answer differs from the walker\'s'
		steps := g_fa_part_rank_steps - before
		assert steps > 0, 'q10 on ${workers} workers: the partitioned pass ranked nothing'
		assert steps <= 140000, 'q10 on ${workers} workers: ${steps} steps to rank the groups of 140,000 rows'
	}
}

// cx-core-code#169 (the intern): a text key interned on the workers reads a plain utf8 chunk's
// strings at their offsets in the chunk's bytes — the hash pass and the partitions' coding build no
// string per row: every plain row is read so twice (hashed, then coded) — and finds a stored
// string's hash in its probe slot; the answers are the walker's, byte for byte, on 3 and 7
// workers. 140,000 rows, a distinct id3 a row: the column leaves its dictionary in every chunk of
// every load range, so the same rows are plain on 3 and 7 workers.
fn test_the_intern_reads_a_utf8_chunk_s_strings_at_their_offsets() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-intern-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// a tuple key with a text part of many groups takes the intern on the workers (a one-part text
	// key of many groups takes the run route when the native kernel is off: fa_intern_runs)
	c := FdCase{'q3t', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id4)] [yield {id3: [\$nth \$key 1], id4: [\$nth \$key 2], v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true}
	prog := fd_program(path, c)
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	mut last := u64(0)
	for workers in [3, 7] {
		g_fused_workers = workers
		before_runs := g_fa_intern_part_runs
		before := g_fa_intern_offset_reads
		fused := fd_eval(prog, false)
		assert fused == walk, 'q3t on ${workers} workers: the kernels\' answer differs from the walker\'s'
		assert g_fa_intern_part_runs > before_runs, 'q3t on ${workers} workers: the key was not interned on the workers'
		reads := g_fa_intern_offset_reads - before
		assert reads > 0, 'q3t on ${workers} workers: no plain utf8 row was read at its offsets'
		assert reads % 2 == 0 && reads <= 2 * 140000, 'q3t on ${workers} workers: ${reads} offset reads for 140,000 rows'
		if workers == 7 {
			assert reads == last, 'q3t: ${last} offset reads on 3 workers, ${reads} on 7 (the same rows are plain)'
		}
		last = reads
	}
}

// cx-private#1957 (columnar.md §5.3, a narrow int key): a one-part int key whose values span fewer
// than fa_int_span values (H2O q4's id4, 1..100) finds a row's group at its value less the least
// value seen — no hash and no probe per row — while a key that spans more (values a billion apart)
// goes on by hash from the chunk that widens it; the answers are the walker's, byte for byte, on 1,
// 3 and 7 workers.
fn test_a_narrow_int_keys_groups_are_found_by_its_value_as_the_walker_groups() {
	// it reads the range pass's own route: the fold in waves (fused_agg_wave.v, its own test) off
	g_fa_wave_off = true
	defer {
		g_fa_wave_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-int-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 100000)) or { panic(err) }
	// a wide key: id4 * 1,000,000,007 in the third chunk only (rows 131,072 on), so the first two
	// chunks find their groups by value and the third goes on by hash
	mut wide := []string{cap: 140001}
	wide << 'k,v'
	for r in 0 .. 140000 {
		k := if r >= 131072 { i64(r % 100) * 1000000007 } else { i64(r % 100) }
		wide << '${k},${r % 15 + 1}'
	}
	wpath := os.join_path(dir, 'w.csv')
	os.write_file(wpath, wide.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'id6', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], count: \$count}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_int_index_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			assert g_fa_int_index_runs > before, '${c.name} on ${workers} workers: no chunk found its groups by value'
		}
	}
	wprog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${wpath}' \"r\"]]] [= \$d [?for [in \$r \$x] [yield {k: [cast \$r.k :int], v: [cast \$r.v :int]}]]] [?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.k] [yield {k: \$key, v: [\$sum \$group/v], count: \$count}]]]"
	g_fused_workers = 0
	wwalk := fd_eval(wprog, true)
	assert !wwalk.starts_with('ERR '), 'wide: ${wwalk.limit(200)}'
	for workers in [1, 3, 7] {
		g_fused_workers = workers
		before_agg := g_fused_agg_runs
		fused := fd_eval(wprog, false)
		assert g_fused_agg_runs > before_agg, 'wide on ${workers} workers: the aggregate kernels did not answer'
		assert fused == wwalk, 'wide on ${workers} workers: the kernels\' answer differs from the walker\'s'
	}
}

// cx-private#1957 (columnar.md §5.3, a near-unique key's table): a partitioned pass whose key opens
// a group on most of its partition's first fa_size_probe rows (H2O q10's six-part key) sizes its
// group table once from that share of the partition's rows, so the table is not re-made larger
// (every slot re-hashed, the codes copied) as the groups arrive; a key of fewer groups than rows
// ((id1, id2): 10,000 groups, about 3,300 a partition on 3 workers) keeps the table it starts with.
// The answers are the walker's, byte for byte, on 3 and 7 workers.
fn test_a_near_unique_keys_group_table_is_sized_once_as_the_walker_groups() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-table-size-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_irun_recs_off = false
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'id1id2', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.id1, \$r.id2)] [yield {key: \$key, v1: [\$sum \$group/v1], count: \$count}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			// https://github.com/cx-home/cx-core-code/issues/270 slice 6: q10's partitions fold into records (the
			// partition's table IS its record array, not counted in g_fa_table_sized) — the walker's
			// bytes, counted; with the records off (g_fa_irun_recs_off) today's table and the asserts below
			g_fa_irun_recs_off = false
			if c.name == 'q10' {
				before_rec := g_fa_irun_rec_runs
				rec := fd_eval(prog, false)
				assert rec == walk, 'q10 on ${workers} workers: the records\' answer differs from the walker\'s'
				assert g_fa_irun_rec_runs > before_rec, 'q10 on ${workers} workers: no partition folded into records'
				g_fa_irun_recs_off = true
			}
			before_agg := g_fused_agg_runs
			before := g_fa_table_late_grows
			before_sized := g_fa_table_sized
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			assert g_fa_table_late_grows == before, '${c.name} on ${workers} workers: a group table grew ${g_fa_table_late_grows - before} times after its partition\'s first ${fa_size_probe} rows'
			if c.name == 'q10' {
				assert g_fa_table_sized > before_sized, 'q10 on ${workers} workers: no group table was sized from its partition\'s rows'
			} else {
				assert g_fa_table_sized == before_sized, '${c.name} on ${workers} workers: a table of few groups was sized from its partition\'s rows'
			}
		}
	}
}

// cx-core-code#163 (TPC-H q6; columnar.md §5.2): `[$sum [?for [in $r $d] [where …]… [yield …]]]`
// over a shaped record list — each [where] an ordered comparison of one field with a literal (a
// text field, dictionary or plain strings, with a quoted string; a decimal field with a decimal
// or an int; an int field with an int), the yield an int or decimal field or the product of two
// decimal fields — is answered on the columns (g_fused_sum_filter_runs, a counter a test reads),
// byte for byte as the walker answers it on 1, 3 and 7 workers: q6's five [where]s and its
// product, a decimal field, an int field, no row kept (0), and terms of both signs.
fn test_a_filtered_sum_is_answered_on_the_columns_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sum-filter-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 140001}
	sb << 'q,p,dc,s,k,n,u'
	mut x := u64(77)
	for r in 0 .. 140000 {
		mut v := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			v[j] = x >> 33
		}
		day := v[3] % 2500
		date := '${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02}'
		sb << '${v[0] % 50 + 1}.00,${v[1] % 9000000 / 100 + 900}.${v[1] % 100:02},0.${v[2] % 11:02},${date},${v[4] % 100},${if v[5] % 2 == 0 {
			'-'
		} else {
			''
		}}${v[5] % 5000}.${v[5] % 97:02},u${r:07}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], dc: [cast \$r.dc :decimal], s: \$r.s, k: [cast \$r.k :int], n: [cast \$r.n :decimal], u: \$r.u}]]]'
	queries := {
		'q6':    '[\$sum [?for [in \$r \$d] [where [>= \$r.s "1994-01-01"]] [where [< \$r.s "1995-01-01"]] [where [>= \$r.dc 0.05]] [where [<= \$r.dc 0.07]] [where [< \$r.q 24]] [yield [* \$r.p \$r.dc]]]]'
		'dec':   '[\$sum [?for [in \$r \$d] [where [> \$r.q 10]] [yield \$r.p]]]'
		'int':   '[\$sum [?for [in \$r \$d] [where [<= \$r.k 50]] [yield \$r.k]]]'
		'none':  '[\$sum [?for [in \$r \$d] [where [< \$r.q 0]] [yield \$r.p]]]'
		'signs': '[\$sum [?for [in \$r \$d] [where [> \$r.u "u0050000"]] [yield \$r.n]]]'
	}
	for name, q in queries {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before := g_fused_sum_filter_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: the columns\' sum ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
			assert g_fused_sum_filter_runs > before, '${name} on ${workers} workers: the sum was not answered on the columns'
		}
	}
}

// cx-core-code#163 (TPC-H q14, q3, q10 …; columnar.md §5.2): a filtered pass-through of a shaped
// record list, `[?for [in $r $d] [where …]… [yield $r]]` — each [where] an ordered comparison or
// an equality of one field with a literal — answers the records every [where] keeps as a shaped
// record list (g_fused_select_runs, a counter a test reads), byte for byte the walker's answer on
// 1, 3 and 7 workers; and a hash join over such a pre-filtered side takes the join's kernel
// (g_fused_runs moves for the selection and again for the join). Red before: a filtered list was a
// list of maps, and a join over it walked every pair (q14 at SF1: no answer in two minutes on a
// 20,000-row side).
fn test_a_filtered_list_stays_a_shaped_list_and_feeds_the_join() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 140001}
	sb << 'q,p,dc,s,k,u'
	mut x := u64(91)
	for r in 0 .. 140000 {
		mut v := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			v[j] = x >> 33
		}
		day := v[3] % 2500
		date := '${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02}'
		sb << '${v[0] % 50 + 1}.00,${v[1] % 9000000 / 100 + 900}.${v[1] % 100:02},0.${v[2] % 11:02},${date},${v[4] % 100},u${r:07}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	mut side := []string{cap: 101}
	side << 'kk,w'
	for k in 0 .. 100 {
		side << '${k},w${k:03}'
	}
	sp := os.join_path(dir, 'side.csv')
	os.write_file(sp, side.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], dc: [cast \$r.dc :decimal], s: \$r.s, k: [cast \$r.k :int], u: \$r.u}]]] [= \$e [?for [in \$r \$y] [yield {kk: [cast \$r.kk :int], w: \$r.w}]]]'
	selects := {
		'month':     '[?for [in \$r \$d] [where [>= \$r.s "1995-09-01"]] [where [< \$r.s "1995-10-01"]] [yield \$r]]'
		'dec-int':   '[?for [in \$r \$d] [where [>= \$r.dc 0.05]] [where [<= \$r.dc 0.07]] [where [< \$r.q 24]] [where [> \$r.k 10]] [yield \$r]]'
		'eq-int':    '[?for [in \$r \$d] [where [= \$r.k 7]] [yield \$r]]'
		'eq-text':   '[?for [in \$r \$d] [where [= \$r.u "u0004242"]] [yield \$r]]'
		'none':      '[?for [in \$r \$d] [where [< \$r.q 0]] [yield \$r]]'
		'array':     '[?for-array [in \$r \$d] [where [< \$r.s "1992-03-01"]] [yield \$r]]'
	}
	for name, q in selects {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] [= \$y [\$csv:rows [\$io:open '${sp}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before := g_fused_select_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: the selection ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
			assert g_fused_select_runs > before, '${name} on ${workers} workers: the selection was not answered on the columns'
		}
	}
	// the join over the pre-filtered side: the selection's kernel, then the join's
	join := '[= \$f [?for [in \$r \$d] [where [>= \$r.s "1995-09-01"]] [where [< \$r.s "1995-10-01"]] [yield \$r]]] [?for [in \$a \$f] [in \$b \$e] [where [= \$a.k \$b.kk]] [yield {u: \$a.u, p: \$a.p, w: \$b.w}]]'
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] [= \$y [\$csv:rows [\$io:open '${sp}' \"r\"]]] ${load} ${join}]"
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), 'join: ${walk.limit(200)}'
	for workers in [1, 3, 7] {
		g_fused_workers = workers
		sel0 := g_fused_select_runs
		runs0 := g_fused_runs
		fused := fd_eval(prog, false)
		assert fused == walk, 'join on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert g_fused_select_runs > sel0, 'join on ${workers} workers: the pre-filtered side was not selected on the columns'
		assert g_fused_runs >= runs0 + 2, 'join on ${workers} workers: the join over the pre-filtered side did not take its kernel'
	}
}

// cx-core-code#163 (TPC-H q12, q16, q19): a selection's [where] may be an and / or / not of
// comparisons (<, <=, >, >=, =, !=) of ONE field with literals — a text field's read once per
// dictionary entry, a number's per row — and still answers on the columns
// (g_fused_select_runs), byte for byte the walker's on 1, 3 and 7 workers: an IN list of texts
// (q12's ship modes), a != on text (q16's brand), an IN list of ints (q16's sizes), a range's
// negation on a decimal, nested and / or; an [or] over two fields runs on the columns too
// (sf_ors_of, cx-core-code#272), the not of one is the walker's.
fn test_a_selection_takes_one_field_s_and_or_not_tree() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-tree-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	modes := ['MAIL', 'SHIP', 'AIR', 'RAIL', 'TRUCK', 'FOB', 'REG AIR']
	mut sb := []string{cap: 140001}
	sb << 'q,dc,m,b,k'
	mut x := u64(4242)
	for _ in 0 .. 140000 {
		mut v := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			v[j] = x >> 33
		}
		sb << '${v[0] % 50 + 1}.00,0.${v[1] % 11:02},${modes[v[2] % u64(modes.len)]},Brand#${v[3] % 5 + 1}${v[3] % 5 + 1},${v[4] % 50}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {q: [cast \$r.q :decimal], dc: [cast \$r.dc :decimal], m: \$r.m, b: \$r.b, k: [cast \$r.k :int]}]]]'
	selects := {
		'in-text': '[?for [in \$r \$d] [where [or [= \$r.m "MAIL"] [= \$r.m "SHIP"]]] [yield \$r]]'
		'ne-text': '[?for [in \$r \$d] [where [!= \$r.b "Brand#44"]] [where [!= \$r.b "Brand#33"]] [yield \$r]]'
		'in-int':  '[?for [in \$r \$d] [where [or [= \$r.k 49] [= \$r.k 14] [= \$r.k 23] [= \$r.k 3]]] [yield \$r]]'
		'not-dec': '[?for [in \$r \$d] [where [not [and [>= \$r.dc 0.05] [<= \$r.dc 0.07]]]] [yield \$r]]'
		'nested':  '[?for [in \$r \$d] [where [and [or [= \$r.m "AIR"] [= \$r.m "REG AIR"]] [not [= \$r.m "AIR"]]]] [where [< \$r.q 11]] [yield \$r]]'
	}
	for name, q in selects {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before := g_fused_select_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: the selection ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
			assert g_fused_select_runs > before, '${name} on ${workers} workers: the selection was not answered on the columns'
		}
	}
	// an [or] over two fields runs on the columns (cx-core-code#272); its not is the walker's
	for two, want in {
		'[?for [in \$r \$d] [where [or [= \$r.m "MAIL"] [= \$r.k 7]]] [yield \$r]]':       true
		'[?for [in \$r \$d] [where [not [or [= \$r.m "MAIL"] [= \$r.k 7]]]] [yield \$r]]': false
	} {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${two}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		before := g_fused_select_runs
		fused := fd_eval(prog, false)
		assert fused == walk, 'two fields: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert (g_fused_select_runs > before) == want, 'two fields (${two}): answered on the columns: ${g_fused_select_runs > before}'
	}
}

// cx-core-code#163 lever 13 (TPC-H q14's $sep: 5.2 s of its 5.3 at SF1 in window 11's stage profile; q14 5.1 s
// on the lever stack 0dc6d5ff, SF1 table 3 round 1): a selection whose yield is a record of kernel terms,
// `[?for [in $r $d] [where …]… [yield {rev: [* $r.p [- 1 $r.dc]], promo: [$str:starts-with $r.t "PROMO"]}]]`
// — each value a field, int or decimal arithmetic of fields and literals (fl_term_of), or a
// [$str:starts-with] of a text field by a literal — answers the kept rows' records as a shaped
// record list (g_fused_select_runs), byte for byte the walker's on 1, 3 and 7 workers, and the sums
// over it (q14's $promo and $total) answer the walker's sums; a value that is no kernel term
// ([$str:upper]) and a starts-with by a field stay the walker's (red: every record yield walks).
fn test_a_selection_yielding_a_record_of_kernel_terms_is_a_shaped_list() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-rec-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 140001}
	sb << 'q,p,dc,s,k,u,t'
	types := ['PROMO BRUSHED TIN', 'STANDARD POLISHED STEEL', 'PROMO ANODIZED COPPER', 'ECONOMY PLATED BRASS']
	mut x := u64(97)
	for r in 0 .. 140000 {
		mut v := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			v[j] = x >> 33
		}
		day := v[3] % 2500
		date := '${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02}'
		sb << '${v[0] % 50 + 1}.00,${v[1] % 9000000 / 100 + 900}.${v[1] % 100:02},0.${v[2] % 11:02},${date},${v[4] % 100},u${r:07},${types[v[5] % 4]}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], dc: [cast \$r.dc :decimal], s: \$r.s, k: [cast \$r.k :int], u: \$r.u, t: \$r.t}]]]'
	month := '[where [>= \$r.s "1995-09-01"]] [where [< \$r.s "1995-10-01"]]'
	fused_recs := {
		// q14's $sep: a decimal product of a field and one minus a field, a starts-with of a
		// dictionary text column
		'q14-sep':   '[?to-array [?for [in \$r \$d] ${month} [yield {rev: [* \$r.p [- 1 \$r.dc]], promo: [\$str:starts-with \$r.t "PROMO"]}]]]'
		// fields of every kind, renamed and reordered
		'fields':    '[?for [in \$r \$d] ${month} [yield {u: \$r.u, kk: \$r.k, price: \$r.p, day: \$r.s}]]'
		// int arithmetic, a starts-with of a plain text column, a literal prefix no row holds
		'int-utf8':  '[?for [in \$r \$d] [where [< \$r.k 10]] [yield {k1: [+ \$r.k 1], k2: [* \$r.k \$r.k], hit: [\$str:starts-with \$r.u "u00042"], none: [\$str:starts-with \$r.u "x"]}]]'
		'none-kept': '[?for [in \$r \$d] [where [< \$r.q 0]] [yield {rev: [* \$r.p \$r.dc]}]]'
	}
	for name, q in fused_recs {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before := g_fused_select_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: the records ${fused.limit(80)} differ from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			assert g_fused_select_runs > before, '${name} on ${workers} workers: the record yield was not answered on the columns'
		}
	}
	// q14's tail over the record list: the two sums answer the walker's
	tail := '[= \$sep [?to-array [?for [in \$r \$d] ${month} [yield {rev: [* \$r.p [- 1 \$r.dc]], promo: [\$str:starts-with \$r.t "PROMO"]}]]]] [= \$promo [\$sum [?for [in \$r \$sep] [where \$r.promo] [yield \$r.rev]]]] [= \$total [\$sum [?for [in \$r \$sep] [yield \$r.rev]]]] (\$promo, \$total)'
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${tail}]"
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), 'q14-tail: ${walk.limit(200)}'
	for workers in [1, 3, 7] {
		g_fused_workers = workers
		before := g_fused_select_runs
		fused := fd_eval(prog, false)
		assert fused == walk, 'q14-tail on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert g_fused_select_runs > before, 'q14-tail on ${workers} workers: \$sep was not answered on the columns'
	}
	// a value that is no kernel term, a starts-with by a field: the walker's
	walker_recs := {
		'upper':       '[?for [in \$r \$d] ${month} [yield {u: [\$str:upper \$r.u]}]]'
		'prefix-field': '[?for [in \$r \$d] ${month} [yield {h: [\$str:starts-with \$r.u \$r.s]}]]'
	}
	for name, q in walker_recs {
		prog2 := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk2 := fd_eval(prog2, true)
		g_fused_workers = 3
		before := g_fused_select_runs
		fused2 := fd_eval(prog2, false)
		assert fused2 == walk2, '${name}: ${fused2.limit(80)} differs from the walker\'s ${walk2.limit(80)}'
		assert g_fused_select_runs == before, '${name}: the columns answered a record the walker builds'
	}
}

// cx-core-code#163 (TPC-H q6): a filtered [$sum] reads each chunk's rows ONCE — every [where] and
// the yield in one row loop, the rows a text field's [where]s drop by one dictionary table — on
// any worker count (g_fused_sum_filter_passes, a counter a test reads: one pass per chunk). The
// answer is the walker's. Red on c112a44c: a pass per [where] and two more (q6: seven per chunk).
fn test_a_filtered_sum_reads_each_chunk_s_rows_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sum-filter-once-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	// 70,000 rows: two chunks (cx.chunk_rows_max = 65,536)
	mut sb := []string{cap: 70001}
	sb << 'q,p,dc,s'
	mut x := u64(91)
	for _ in 0 .. 70000 {
		mut v := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			v[j] = x >> 33
		}
		day := v[3] % 2500
		date := '${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02}'
		sb << '${v[0] % 50 + 1}.00,${v[1] % 9000000 / 100 + 900}.${v[1] % 100:02},0.${v[2] % 11:02},${date}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], dc: [cast \$r.dc :decimal], s: \$r.s}]]]'
	q := '[\$sum [?for [in \$r \$d] [where [>= \$r.s "1994-01-01"]] [where [< \$r.s "1995-01-01"]] [where [>= \$r.dc 0.05]] [where [<= \$r.dc 0.07]] [where [< \$r.q 24]] [yield [* \$r.p \$r.dc]]]]'
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	for workers in [1, 2, 5] {
		g_fused_workers = workers
		runs := g_fused_sum_filter_runs
		passes := g_fused_sum_filter_passes
		fused := fd_eval(prog, false)
		assert fused == walk, 'on ${workers} workers: the columns\' sum ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert g_fused_sum_filter_runs == runs + 1, 'on ${workers} workers: the sum was not answered on the columns'
		assert g_fused_sum_filter_passes == passes + 2, 'on ${workers} workers: ${g_fused_sum_filter_passes - passes} row passes over the two chunks, not one per chunk'
	}
}

// cx-private#1957 (H2O q3, q7; columnar.md §5.3): a one-text-key group-by of many groups reads a
// partition's cells from their chunks in row order, once — the pass that lists the key's rows by
// hash partition carries their read cells in the partition runs (fa_intern_runs), and each
// partition's walk codes its strings and folds its groups from the run (fa_irun_fold); the one
// read by partition entry is the string a probe compares. g_fa_part_cell_gathers counts the cells a
// partition's fold read from the chunks by partition entry (a test reads it). The answers are the
// walker's on 3 and 7 workers. Red on c5b10f98: two cells a row on q3 (the sum's v1 in the fold,
// the mean's v3 in its layout) and two on q7 (the two layouts).
fn test_a_text_keys_partitions_gather_no_cell_by_entry() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-no-cell-gather-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			runs := g_fa_part_intern_runs
			gathers := g_fa_part_cell_gathers
			fused := fd_eval(prog, false)
			assert g_fa_part_intern_runs == runs + 1, '${c.name} on ${workers} workers: the partitioned text-key pass did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			assert g_fa_part_cell_gathers == gathers, '${c.name} on ${workers} workers: ${(g_fa_part_cell_gathers - gathers) / u64(rows)} cells a row read from the chunks by partition entry, not none'
		}
	}
}

// cx-private#1957 (H2O q3, q7): a one-part text key's partition walk (fa_irun_fold) visits each
// group's rows in row order, so an aggregate that is a left fold in row order or needs no order —
// a float column's sum or mean (from 0.0), an int column's max or min — folds in that walk, and its
// column is not laid out per group after it (a layout of a 1e7-row column is 80 MB and a scatter
// pass). g_fa_run_laid_cells counts the cells the walk laid out. The answers are the walker's on 3
// and 7 workers. Red on a7b0582: one cell a row on q3 (the mean's v3), two on q7 (v1 and v2), two on
// the mixed case.
fn test_a_text_keys_runs_fold_in_the_walk_what_needs_no_layout() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-no-layout-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
		FdCase{'mixed', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, s: [\$sum \$group/v3], m: [\$math:mean \$group/v3], hi: [\$max \$group/v1], lo: [\$min \$group/v1]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			runs := g_fa_part_intern_runs
			laid := g_fa_run_laid_cells
			fused := fd_eval(prog, false)
			assert g_fa_part_intern_runs == runs + 1, '${c.name} on ${workers} workers: the partitioned text-key pass did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			assert g_fa_run_laid_cells == laid, '${c.name} on ${workers} workers: ${(g_fa_run_laid_cells - laid) / u64(rows)} cells a row laid out per group after the walk, not none'
		}
	}
}

// cx-private#1957: a one-part text key's run route writes every slot of its runs, its layouts and
// its rank array before it reads one, so none of them is zero-filled first (a fill of the four
// row-order runs alone is ~240 MB on H2O q3 at 1e7 rows, on the calling thread).
fn test_a_text_keys_runs_are_not_zero_filled_before_they_are_written() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 0)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			runs := g_fa_part_intern_runs
			fills := g_fa_run_fill_bytes
			fused := fd_eval(prog, false)
			assert g_fa_part_intern_runs == runs + 1, '${c.name} on ${workers} workers: the partitioned text-key pass did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			assert g_fa_run_fill_bytes == fills, '${c.name} on ${workers} workers: ${(g_fa_run_fill_bytes - fills) / u64(rows)} bytes a row zero-filled before being written, not none'
		}
	}
}

// A tuple key whose parts' codes fit one machine word together (H2O q10: id1..id6 — two
// dictionary parts, one interned text part, three int parts) is keyed by one packed code: the
// group tables hold one code a group, a probe compares one, the answers read the keys from each
// group's first row as before (cx-private#1957).
fn test_a_tuple_key_whose_parts_fit_one_word_is_keyed_by_one_packed_code() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-packed-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.id6)] [yield {id4: [\$nth \$key 1], id6: [\$nth \$key 2], v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by (\$r.id2, \$r.id4)] [yield {id2: [\$nth \$key 1], id4: [\$nth \$key 2], n: \$count, v1: [\$sum \$group/v1], v2: [\$max \$group/v2]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			packed := g_fa_packed_key_runs
			fused := fd_eval(prog, false)
			assert g_fa_packed_key_runs == packed + 1, '${c.name} on ${workers} workers: the tuple key was not packed into one code'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
		}
	}
}

// A packed tuple key of many groups takes the run route: its rows listed by hash partition with
// the code and the read cells, each partition folded in one walk over its run — no code array per
// row and no gather by partition entry (cx-private#1957, H2O q10).
fn test_a_packed_tuple_key_of_many_groups_takes_the_run_route() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-packed-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'q10i', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id6)] [yield {id3: [\$nth \$key 1], id6: [\$nth \$key 2], v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3], hi: [\$max \$group/v1]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			packed := g_fa_packed_key_runs
			runs := g_fa_part_intern_runs
			fused := fd_eval(prog, false)
			assert g_fa_packed_key_runs == packed + 1, '${c.name} on ${workers} workers: the tuple key was not packed into one code'
			assert g_fa_part_intern_runs == runs + 1, '${c.name} on ${workers} workers: the packed key was not folded from partition runs'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s: ${fd_first_diff(fused, walk)}'
		}
	}
}

// cx-private#1957 (H2O q10: six key parts, 1e7 groups in 1e7 rows): a packed key that opens a group
// on nearly every row of the first chunk is near-unique, and its rows are listed in several
// partitions a worker (fa_part_fan: the fewest of 2, 4, 8, 16 that leave a partition fa_fan_rows
// rows), each worker folding its partitions one after another from a table that stays in its cache.
// The groups, their order and every fold are the walker's for any count of partitions: 3 and 7
// workers, one partition a worker (the file's 140,000 rows are under the built size) and 16.
fn test_a_near_unique_packed_keys_runs_take_several_partitions_a_worker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-fanned-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_fan_rows = 0
		g_fa_irun_recs_off = false
	}
	rows := 140000
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(rows, 40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q10', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], count: \$count}]]', true, true},
		FdCase{'q10i', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id3, \$r.id6)] [yield {id3: [\$nth \$key 1], id6: [\$nth \$key 2], v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3], hi: [\$max \$group/v1]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [3, 7] {
			g_fused_workers = workers
			// https://github.com/cx-home/cx-core-code/issues/270 slice 6: q10's partitions fold into records, which
			// cut a share at fa_rec_rows (fa_part_fan) — the walker's bytes, counted; with the records off
			// (g_fa_irun_recs_off) today's table and the asserts below
			g_fa_irun_recs_off = false
			g_fa_fan_rows = 0
			if c.name == 'q10' {
				before_rec := g_fa_irun_rec_runs
				rec := fd_eval(prog, false)
				assert rec == walk, 'q10 on ${workers} workers: the records\' answer differs from the walker\'s: ${fd_first_diff(rec, walk)}'
				assert g_fa_irun_rec_runs > before_rec, 'q10 on ${workers} workers: no partition folded into records'
				g_fa_irun_recs_off = true
			}
			// the rows a partition as built: a worker's share of 140,000 rows is under it, one partition a worker
			g_fa_fan_rows = 0
			mut fanned := g_fa_fanned_runs
			mut fused := fd_eval(prog, false)
			assert g_fa_fanned_runs == fanned, '${c.name} on ${workers} workers: a worker\'s small share was listed in several partitions'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s: ${fd_first_diff(fused, walk)}'
			// 2,048 rows a partition: 16 partitions a worker (the most), each worker folding its own in turn
			g_fa_fan_rows = 2048
			fanned = g_fa_fanned_runs
			runs := g_fa_part_intern_runs
			fused = fd_eval(prog, false)
			assert g_fa_fanned_runs == fanned + 1, '${c.name} on ${workers} workers: the near-unique packed key\'s runs took one partition a worker'
			assert g_fa_part_intern_runs == runs + 1, '${c.name} on ${workers} workers: the packed key was not folded from partition runs'
			assert fused == walk, '${c.name} on ${workers} workers, 16 partitions a worker: the kernels\' answer differs from the walker\'s: ${fd_first_diff(fused, walk)}'
		}
	}
}

// fd_first_diff shows where two answers first differ (a window of each around it).
// cx-private#1957 (columnar.md §5.3, the aggregates a per-group buffer answers): a group's median
// is the value a sort leaves in the middle (an even count: the mean of the two there), and the
// fold finds it by selection in a copy of the group's values — H2O q6's fold sorted every group
// whole. fa_median answers what the sort answers on every shape of group (one value, two, odd and
// even counts, equal values, runs already in order or reversed, a sawtooth, few distinct values),
// and the kernels' medians are the walker's, byte for byte, on 1, 3 and 7 workers — groups of
// about 1,400 rows (id4), of about 14 (id4, id5), of 140 under a text key (id3) and of 28,000 (v1).
fn test_a_groups_median_is_found_by_selection_as_the_walker_sorts() {
	mut x := u64(987654321)
	mut shapes := [][]f64{}
	for n in [1, 2, 3, 4, 5, 11, 12, 13, 14, 25, 26, 100, 101, 1000, 1001, 4096, 5003] {
		mut rnd := []f64{len: n}
		mut few := []f64{len: n}
		mut up := []f64{len: n}
		mut down := []f64{len: n}
		mut same := []f64{len: n}
		mut saw := []f64{len: n}
		mut pipe := []f64{len: n}
		for i in 0 .. n {
			x = x * 6364136223846793005 + 1442695040888963407
			rnd[i] = f64(i64(x >> 33) % 10000000 - 5000000) / 1000.0
			few[i] = f64((x >> 40) % 3)
			up[i] = f64(i) * 0.5
			down[i] = f64(n - i) * 0.25
			same[i] = 7.5
			saw[i] = f64(i % 7) - 3.0
			pipe[i] = if i < n / 2 { f64(i) } else { f64(n - i) }
		}
		shapes << [rnd, few, up, down, same, saw, pipe]
	}
	for vs in shapes {
		n := vs.len
		mut sorted := vs.clone()
		sorted.sort()
		want := if n % 2 == 1 { sorted[n / 2] } else { (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0 }
		mut work := vs.clone()
		got := fa_median(mut work, n)
		assert got == want, 'fa_median of ${n} values (first ${vs[0]}): ${got}, the sort\'s ${want}'
		// a longer buffer than the group (the fold's reused copy): only the first n are read
		mut long := vs.clone()
		long << [-1.0e300, 1.0e300, -1.0e300]
		assert fa_median(mut long, n) == want, 'fa_median of ${n} values in a longer buffer'
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-median-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 1000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'id4', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, md: [\$math:median \$group/v3], sd: [\$math:stddev \$group/v3]}]]', true, true},
		FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.id5)] [yield {id4: [\$nth \$key 1], id5: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]', true, true},
		FdCase{'text', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, n: \$count, md: [\$math:median \$group/v3]}]]', true, true},
		FdCase{'v1', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.v1] [yield {k: \$key, md: [\$math:median \$group/v3], s: [\$sum \$group/v3]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_median_selects
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
				walk)}'
			assert g_fa_median_selects > before, '${c.name} on ${workers} workers: no group\'s median was found by selection'
		}
	}
}

// cx-private#1957 (columnar.md §5.3, the per-group layout): the chunk-range pass lays a column
// another aggregate reads out per group in row order, and every slot of a layout is written by
// the workers' placing pass (a group's slots are its rows) — so the layouts, and each range's
// row-to-group array, are allocated without a zero fill: the fill was a pass over the whole layout
// on the calling thread before the workers wrote it (measure/core-data-epic-q90: 4.5 to 6.6 ms of
// H2O q4's 10, 10 to 13 of q9's 24). The answers are the walker's, byte for byte, on 1, 3 and 7
// workers: a float mean (q4), a median and a deviation (q6's, by a key of 1,500 groups), an int and a
// float column's correlation (q9's).
fn test_the_range_pass_s_layouts_are_not_zero_filled_before_they_are_written() {
	// the layout route: https://github.com/cx-home/cx-core-code/issues/339 P8 (K1)'s correlation walk
	// (fa_corr_walk, its own test fused_agg_corr_walk_test.v) off — at one worker it lays out no column
	g_fa_corr_walk_off = true
	defer {
		g_fa_corr_walk_off = false
	}
	// it reads the range pass's own route: the fold in waves (fused_agg_wave.v, its own test) off,
	// and on one worker the layout (a float mean is summed in the scan there:
	// fused_agg_fsum_scan_test.v, https://github.com/cx-home/cx-core-code/issues/339 S5)
	g_fa_wave_off = true
	g_fa_fsum_off = true
	defer {
		g_fa_wave_off = false
		g_fa_fsum_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-lay-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_seg_off = false
	}
	// the layout route (a float mean by few groups takes the segment route: fused_agg_seg_test.v)
	g_fa_seg_off = true
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 1000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.v2)] [yield {id4: [\$nth \$key 1], v2: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.v2)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v3]] {id2: [\$nth \$key 1], v2: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_lay_unfilled
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
				walk)}'
			assert g_fa_lay_unfilled == before + 1, '${c.name} on ${workers} workers: the range pass allocated no layout without a fill'
		}
	}
}

// cx-private#1957 (columnar.md §5.3, the per-group layout): a chunk-range pass that lays a column
// out keeps each row's group for the placing pass; the scan writes it once, at the row's slot of
// the range's row-group array — before, it wrote a chunk's groups into a buffer and copied the
// buffer into the array, a second pass over every row (measure/core-data-epic-q90: the scan 4.5 ms
// of H2O q4's 10 against a 4.0 ms bar). The answers are the walker's, byte for byte, on 1, 3 and 7
// workers, by a one-int key (q4), a packed key (q6's, q9's shapes).
fn test_the_range_pass_writes_each_row_s_group_once_where_the_placing_reads_it() {
	// the layout route: https://github.com/cx-home/cx-core-code/issues/339 P8 (K1)'s correlation walk
	// (fa_corr_walk, its own test fused_agg_corr_walk_test.v) off — at one worker it lays out no column
	g_fa_corr_walk_off = true
	defer {
		g_fa_corr_walk_off = false
	}
	// it reads the range pass's own route: the fold in waves (fused_agg_wave.v, its own test) off,
	// and on one worker the layout (a float mean is summed in the scan there:
	// fused_agg_fsum_scan_test.v, https://github.com/cx-home/cx-core-code/issues/339 S5)
	g_fa_wave_off = true
	g_fa_fsum_off = true
	defer {
		g_fa_wave_off = false
		g_fa_fsum_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-gid-direct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_seg_off = false
	}
	// the layout route (a float mean by few groups takes the segment route: fused_agg_seg_test.v)
	g_fa_seg_off = true
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 1000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.v2)] [yield {id4: [\$nth \$key 1], v2: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.v2)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v3]] {id2: [\$nth \$key 1], v2: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_gid_direct
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
				walk)}'
			assert g_fa_gid_direct == before + 1, '${c.name} on ${workers} workers: the scan did not write each row\'s group in place'
		}
	}
}

// cx-private#1957 (columnar.md §5.3, the per-group layout): a chunk-range pass that lays more than
// one column out (none with null cells) places them in one walk over the rows — a row's group and
// the group's next slot read once, each column's cell written at that slot — where it walked the
// rows once a column, each walk with its own copy of the slots (measure/core-data-epic-q90: the
// layout 4.5 to 6.6 ms of H2O q4's 10, three float columns; 10 to 13 of q9's 24, two columns). The
// answers are the walker's, byte for byte, on 1, 3 and 7 workers: three float columns, two int
// columns' correlation (q9's shape), an int and a float column's, two float columns; one
// laid-out column (q6's shape) is placed by its own walk.
fn test_the_range_pass_places_its_laid_out_columns_in_one_walk() {
	// the layout route: https://github.com/cx-home/cx-core-code/issues/339 P8 (K1)'s correlation walk
	// (fa_corr_walk, its own test fused_agg_corr_walk_test.v) off — at one worker it lays out no column
	g_fa_corr_walk_off = true
	defer {
		g_fa_corr_walk_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-place-joint-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 1000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'three floats', '[?for [in \$r \$d] [= \$a \$r.v3] [= \$b \$r.v3] [= \$c \$r.v3] [group-by \$r.id4] [yield {id4: \$key, a: [\$math:mean \$group/a], b: [\$math:stddev \$group/b], c: [\$math:median \$group/c]}]]', true, true},
		FdCase{'two ints', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id4] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v2]] {id4: \$key, r2: [* \$c \$c]}]]]', true, true},
		FdCase{'two floats', '[?for [in \$r \$d] [= \$v3 \$r.v3] [= \$w \$r.v3] [group-by (\$r.id4, \$r.v2)] [yield {id4: [\$nth \$key 1], v2: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_w: [\$math:stddev \$group/w]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.v2)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v3]] {id2: [\$nth \$key 1], v2: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_place_joint
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
				walk)}'
			assert g_fa_place_joint == before + 1, '${c.name} on ${workers} workers: the laid-out columns were not placed in one walk'
		}
	}
	// one laid-out column: its own walk
	one := fd_program(path, FdCase{'one column', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, sd: [\$math:stddev \$group/v3]}]]', true, true})
	g_fused_workers = 3
	before_one := g_fa_place_joint
	before_lay := g_fa_lay_unfilled
	_ := fd_eval(one, false)
	assert g_fa_lay_unfilled == before_lay + 1, 'one column: the range pass laid nothing out'
	assert g_fa_place_joint == before_one, 'one column: counted as a joint placing'
}

// cx-private#1957 (columnar.md §5.3, a packed tuple key): a tuple key packed into one code whose
// codes number at most fa_pack_span (H2O q6's (id4, id5) and q9's (id2, id4): two parts of 100
// values, 14 bits; here (id4, v2), (id2, v2) and (id1, v2), 1,500 groups, so the chunk-range pass
// answers them) finds a row's group at its code — a slot array a worker, as a narrow int key
// finds it at its value — and the ranges' groups merge at the code too; each group is still in
// the range's hash table from its first row. Before, every row and every range's every group
// probed a hash table (measure/core-data-epic-q90: the scan 6.8 to 7.2 ms against 4.5 for q4's
// one int key, the merge 2 ms). A packed key of more codes ((id6, id4): 18 bits) keeps the hash.
// The answers are the walker's, byte for byte, on 1, 3 and 7 workers.
fn test_a_packed_key_of_few_codes_finds_its_groups_at_the_code_as_the_walker_groups() {
	// it reads the range pass's own route: the fold in waves (fused_agg_wave.v, its own test) off
	g_fa_wave_off = true
	defer {
		g_fa_wave_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-pack-index-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_wide_csv(140000, 1000)) or { panic(err) }
	spath := os.join_path(dir, 's.csv')
	os.write_file(spath, fd_csv(fd_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id4, \$r.v2)] [yield {id4: [\$nth \$key 1], v2: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_v3: [\$math:stddev \$group/v3]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.v2)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v3]] {id2: [\$nth \$key 1], v2: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
		FdCase{'sums', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.v2)] [yield {id1: [\$nth \$key 1], v2: [\$nth \$key 2], n: \$count, v1: [\$sum \$group/v1], m1: [\$math:mean \$group/v1], v3: [\$sum \$group/v3]}]]', true, true},
	]
	for c in cases {
		prog := fd_program(path, c)
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before := g_fa_pack_index_runs
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
				walk)}'
			assert g_fa_pack_index_runs == before + 1, '${c.name} on ${workers} workers: the packed key\'s groups were not found at the code'
		}
	}
	// 18 bits of code: the hash table, as before
	wide := FdCase{'wide', '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.id6, \$r.id4)] [yield {id6: [\$nth \$key 1], id4: [\$nth \$key 2], v1: [\$sum \$group/v1]}]]', true, true}
	wprog := fd_program(spath, wide)
	g_fused_workers = 0
	wwalk := fd_eval(wprog, true)
	assert !wwalk.starts_with('ERR '), 'wide: ${wwalk.limit(200)}'
	before_agg := g_fused_agg_runs
	packed := g_fa_packed_key_runs
	before := g_fa_pack_index_runs
	wfused := fd_eval(wprog, false)
	assert g_fused_agg_runs > before_agg, 'wide: the aggregate kernels did not answer'
	assert wfused == wwalk, 'wide: the kernels\' answer differs from the walker\'s'
	assert g_fa_packed_key_runs == packed + 1, 'wide: the key was not packed'
	assert g_fa_pack_index_runs == before, 'wide: a key of 18 bits of code found its groups at the code'
}

fn fd_first_diff(a string, b string) string {
	mut i := 0
	for i < a.len && i < b.len && a[i] == b[i] {
		i++
	}
	lo := if i > 120 { i - 120 } else { 0 }
	ha := if i + 120 < a.len { i + 120 } else { a.len }
	hb := if i + 120 < b.len { i + 120 } else { b.len }
	return 'at ${i}: fused «${a[lo..ha]}» walker «${b[lo..hb]}»'
}

// The big arrays every worker of a pass writes once — the chunk-range pass's per-group layouts
// and a text key's partition run arrays — are paged scratch (fa_scratch): fresh pages mapped in
// pieces, released when the pass has folded them (cx-private#1957). With the least size set low
// the passes take them, answer as the walker does, and leave none mapped; at the shipped least
// size these small lists take none.
fn test_a_pass_takes_its_big_all_worker_arrays_as_paged_scratch_and_releases_them() {
	// the layout route: https://github.com/cx-home/cx-core-code/issues/339 P8 (K1)'s correlation walk
	// (fa_corr_walk, its own test fused_agg_corr_walk_test.v) off — at one worker it lays out no column
	g_fa_corr_walk_off = true
	defer {
		g_fa_corr_walk_off = false
	}
	// it reads the range pass's own route: the fold in waves (fused_agg_wave.v, its own test) off
	g_fa_wave_off = true
	defer {
		g_fa_wave_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-scratch-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_scratch_min = 0
		g_fa_seg_off = false
	}
	// the layout route (a float mean by few groups takes the segment route: fused_agg_seg_test.v)
	g_fa_seg_off = true
	caps_set_all()
	effects_trace_disable()
	few := os.join_path(dir, 'few.csv')
	os.write_file(few, fd_wide_csv(140000, 1000)) or { panic(err) }
	many := os.join_path(dir, 'many.csv')
	os.write_file(many, fd_wide_csv(140000, 0)) or { panic(err) }
	range_cases := [
		FdCase{'q4', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q6', '[?for [in \$r \$d] [= \$v3 \$r.v3] [= \$w \$r.v3] [group-by (\$r.id4, \$r.v2)] [yield {id4: [\$nth \$key 1], v2: [\$nth \$key 2], median_v3: [\$math:median \$group/v3], sd_w: [\$math:stddev \$group/w]}]]', true, true},
		FdCase{'q9', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id2, \$r.v2)] [yield [?let [= \$c [\$math:correlation \$group/v1 \$group/v3]] {id2: [\$nth \$key 1], v2: [\$nth \$key 2], r2: [* \$c \$c]}]]]', true, true},
		FdCase{'one column', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, sd: [\$math:stddev \$group/v3]}]]', true, true},
	]
	run_cases := [
		FdCase{'q3', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]', true, true},
		FdCase{'q7', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [group-by \$r.id3] [yield {id3: \$key, range_v1_v2: [- [\$max \$group/v1] [\$min \$group/v2]]}]]', true, true},
		FdCase{'q3 median', '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, m: [\$math:median \$group/v3], sd: [\$math:stddev \$group/v3]}]]', true, true},
	]
	for pi, path in [few, many] {
		cases := if pi == 0 { range_cases } else { run_cases }
		for c in cases {
			prog := fd_program(path, c)
			g_fused_workers = 0
			g_fa_scratch_min = 0
			walk := fd_eval(prog, true)
			assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
			for workers in [1, 3, 7] {
				g_fused_workers = workers
				// the shipped least size: a list this small takes its arrays from the heap
				g_fa_scratch_min = 0
				plain := g_fa_scratch_maps
				assert fd_eval(prog, false) == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
				assert g_fa_scratch_maps == plain, '${c.name} on ${workers} workers: a small array was mapped'
				// a low least size: the arrays are mapped, in pieces of that size
				g_fa_scratch_min = 65536
				before := g_fa_scratch_maps
				before_agg := g_fused_agg_runs
				fused := fd_eval(prog, false)
				assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
				assert fused == walk, '${c.name} on ${workers} workers, paged: the kernels\' answer differs from the walker\'s ${fd_first_diff(fused,
					walk)}'
				fa_scratch_settle()
				assert g_fa_scratch_live == 0, '${c.name} on ${workers} workers: ${g_fa_scratch_live} paged arrays were left mapped'
				$if macos {
					if pi == 0 || workers > 1 {
						assert g_fa_scratch_maps > before, '${c.name} on ${workers} workers: no array was paged scratch'
					}
				} $else {
					assert g_fa_scratch_maps == before, '${c.name} on ${workers} workers: an array was mapped off macOS'
				}
			}
		}
	}
}

// cx-core-code#163 (TPC-H q1, q3, q5, q7–q10): a grouped comprehension over a shaped list whose
// bindings are arithmetic — + - * of fields, earlier bindings and int or decimal literals, as
// [= $dp [* $l.p [- 1 $l.d]]] — runs fused, column at a time, and answers as the walker: a decimal
// result at the scale exact_dec_fold gives it (the wider scale for + and -, the summed scale for *),
// an int result while it stays an i64. A float operand is a kernel too since cx-core-code#272 (f64
// from the first float on, the walker's left fold; fused_float_arith_test.v). A product or sum past
// the i64 or the fixed point, a decimal with a float, or a text operand leaves the walker the
// comprehension (its bigint, its refusal).
fn test_a_grouping_s_arithmetic_bindings_are_kernels_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-arith-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := ['g,f,q,p,d,t,big,fl']
	mut x := u64(4242)
	flags := ['A', 'N', 'R']
	for i in 0 .. 20000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		cents := i64(r % 10000000) + 90000
		big := if i % 501 == 3 { i64(3037000500) + i64(r % 7) } else { i64(r % 100000) }
		sb << '${r % 7 + 1},${flags[int(r % 3)]},${r % 50 + 1},${cents / 100}.${cents % 100:02},0.0${r % 10},0.0${(r >> 5) % 9},${big},${f64(r % 1000) / 8.0}'
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], f: \$r.f, q: [cast \$r.q :int], p: [cast \$r.p :decimal], d: [cast \$r.d :decimal], t: [cast \$r.t :decimal], big: [cast \$r.big :int], fl: [cast \$r.fl :float]}]]]'
	// name: query, a fused pass answers it. A binding whose outer op is + or - is a kernel too, reported
	// :add / :sub (cx.md's plan report; the owner's answer to the DECISION-ASK on #163): int,
	// dec-lit, variadic and q9 (its profit, an outer -) hold one.
	cases := {
		'inner':    ['[?for [in \$l \$d] [= \$y [* [+ \$l.q 1] [- \$l.p 0.125]]] [= \$x [* [- \$l.g \$l.q] 2]] [group-by \$l.g] [yield (\$key, [\$sum \$group/y], [\$sum \$group/x], [\$min \$group/x])]]', 'y']
		'mul-lit':  ['[?for [in \$l \$d] [= \$y [* \$l.p 1.5]] [= \$v [* \$l.d \$l.t \$l.q]] [group-by \$l.f] [yield (\$key, [\$sum \$group/y], [\$sum \$group/v])]]', 'y']
		'q1':       ['[?for [in \$l \$d] [= \$qty \$l.q] [= \$price \$l.p] [= \$dp [* \$l.p [- 1 \$l.d]]] [= \$ch [* [* \$l.p [- 1 \$l.d]] [+ 1 \$l.t]]] [group-by (\$l.f, \$l.g)] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/qty], [\$sum \$group/price], [\$sum \$group/dp], [\$sum \$group/ch])]]', 'y']
		'named':    ['[?for [in \$l \$d] [= \$p \$l.p] [= \$dp [* \$p [- 1 \$l.d]]] [group-by \$l.f] [yield (\$key, [\$sum \$group/dp], [\$max \$group/dp])]]', 'y']
		'int':      ['[?for [in \$l \$d] [= \$y [+ [* \$l.q 2] 1]] [= \$z [- \$l.g \$l.q]] [group-by \$l.g] [yield (\$key, [\$sum \$group/y], [\$sum \$group/z], [\$min \$group/z])]]', 'y']
		'dec-lit':  ['[?for [in \$l \$d] [= \$y [* \$l.p 1.5]] [= \$w [- \$l.p 0.125]] [group-by \$l.f] [yield (\$key, [\$sum \$group/y], [\$sum \$group/w])]]', 'y']
		'variadic': ['[?for [in \$l \$d] [= \$w [+ \$l.q \$l.p 1]] [= \$v [* \$l.d \$l.t \$l.q]] [group-by \$l.g] [yield (\$key, [\$sum \$group/w], [\$sum \$group/v])]]', 'y']
		'q9':       ['[?for [in \$l \$d] [= \$amt [- [* \$l.p [- 1 \$l.d]] [* \$l.t \$l.q]]] [group-by \$l.f] [order-by \$key] [yield (\$key, [\$sum \$group/amt])]]', 'y']
		'unread':   ['[?for [in \$l \$d] [= \$z [* \$l.p \$l.d]] [group-by \$l.f] [yield (\$key, \$count)]]', 'y']
		'rep':      ['[?for [in \$l \$d] [= \$dp [* \$l.p [- 1 \$l.d]]] [group-by \$l.g] [yield (\$key, \$dp, [\$sum \$group/dp])]]', 'y']
		'overflow': ['[?for [in \$l \$d] [= \$y [* \$l.big \$l.big]] [group-by \$l.f] [yield (\$key, [\$sum \$group/y])]]', 'n']
		'float':    ['[?for [in \$l \$d] [= \$y [* \$l.fl 2]] [group-by \$l.f] [yield (\$key, [\$sum \$group/y])]]', 'y']
		'dec-float': ['[?for [in \$l \$d] [= \$y [* \$l.p \$l.fl]] [group-by \$l.f] [yield (\$key, [\$sum \$group/y])]]', 'n']
		'text':     ['[?for [in \$l \$d] [= \$y [* \$l.f 2]] [group-by \$l.g] [yield (\$key, [\$sum \$group/y])]]', 'n']
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c[0]}]"
			walk := fd_eval(prog, true)
			before := g_fused_runs
			fused := fd_eval(prog, false)
			if name != 'text' {
				assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
			}
			assert walk == fused, '${name} on ${workers}: the answers differ: ${fd_first_diff(walk, fused)}'
			ran := g_fused_runs > before
			assert ran == (c[1] == 'y'), '${name} on ${workers}: a fused pass ran: ${ran}'
			if name in ['int', 'q9'] {
				// each binding's kernel is its outer op (cx.md's plan report): + is :add, - is :sub
				pr := g_plan_runs.last()
				want := if name == 'int' { ['kernel:add', 'kernel:sub'] } else { ['kernel:sub'] }
				got := pr.clauses[1..want.len + 1].map('${it.ran}:${it.kernel}')
				assert got == want, '${name} on ${workers}: the bindings ran ${got}'
			}
		}
	}
}

// cx-core-code#163 (TPC-H q1 as written, q3, q4, q5, q10, q12, q14): a grouping over a shaped list
// whose [where]s before [group-by] test the record's own fields — <, <=, >, >=, =, != against a
// literal, or one field's and / or / not tree — runs fused: the scan groups only the rows every
// [where] keeps (the selection's kernels, sf_keep_col), and answers as the walker. A [where] over a
// binding, or the not of an [or] over two fields, leaves the walker the comprehension (an [or]
// over two fields runs on the columns, sf_ors_of, cx-core-code#272).
fn test_a_grouping_s_wheres_before_its_group_by_are_kernels_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-where-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := ['g,f,s,q,p,d']
	mut x := u64(777)
	flags := ['A', 'N', 'R']
	for i in 0 .. 20000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		cents := i64(r % 10000000) + 90000
		sb << '${r % 7 + 1},${flags[int(r % 3)]},199${(r >> 3) % 9}-0${(r >> 7) % 9 + 1}-1${(r >> 11) % 9},${r % 50 + 1},${cents / 100}.${cents % 100:02},0.0${r % 10}'
		_ = i
	}
	path := os.join_path(dir, 'li.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], f: \$r.f, s: \$r.s, q: [cast \$r.q :int], p: [cast \$r.p :decimal], d: [cast \$r.d :decimal]}]]]'
	cases := {
		'q1':      ['[?for [in \$l \$d] [where [<= \$l.s "1998-09-02"]] [= \$qty \$l.q] [= \$dp [* \$l.p [- 1 \$l.d]]] [group-by (\$l.f, \$l.g)] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/qty], [\$sum \$group/dp])]]', 'y']
		'agg':     ['[?for [in \$l \$d] [where [> \$l.q 25]] [= \$p \$l.p] [group-by \$l.f] [yield (\$key, \$count, [\$sum \$group/p])]]', 'y']
		'between': ['[?for [in \$l \$d] [where [>= \$l.d 0.05]] [where [<= \$l.d 0.07]] [= \$q \$l.q] [group-by \$l.g] [yield (\$key, \$count, [\$sum \$group/q])]]', 'y']
		'tree':    ['[?for [in \$l \$d] [where [or [= \$l.f "A"] [= \$l.f "R"]]] [= \$q \$l.q] [group-by \$l.g] [yield (\$key, [\$sum \$group/q])]]', 'y']
		'between-binding': ['[?for [in \$l \$d] [= \$q \$l.q] [where [!= \$l.f "N"]] [= \$dp [* \$l.p \$l.d]] [group-by \$l.f] [yield (\$key, [\$sum \$group/q], [\$sum \$group/dp])]]', 'y']
		'none-kept': ['[?for [in \$l \$d] [where [> \$l.q 1000]] [= \$q \$l.q] [group-by \$l.g] [yield (\$key, \$count)]]', 'y']
		'rep':     ['[?for [in \$l \$d] [where [< \$l.s "1995-01-01"]] [= \$dp [* \$l.p \$l.d]] [group-by \$l.g] [yield (\$key, \$dp, \$l.s, [\$sum \$group/dp])]]', 'y']
		'on-binding': ['[?for [in \$l \$d] [= \$q \$l.q] [where [> \$q 25]] [group-by \$l.g] [yield (\$key, \$count)]]', 'n']
		'two-fields': ['[?for [in \$l \$d] [where [or [= \$l.f "A"] [> \$l.q 40]]] [group-by \$l.g] [yield (\$key, \$count)]]', 'y']
		'not-two':    ['[?for [in \$l \$d] [where [not [or [= \$l.f "A"] [> \$l.q 40]]]] [group-by \$l.g] [yield (\$key, \$count)]]', 'n']
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c[0]}]"
			walk := fd_eval(prog, true)
			before := g_fused_runs
			fused := fd_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
			assert walk == fused, '${name} on ${workers}: the answers differ: ${fd_first_diff(walk, fused)}'
			ran := g_fused_runs > before
			assert ran == (c[1] == 'y'), '${name} on ${workers}: a fused pass ran: ${ran}'
		}
	}
}

// fd_shadow_csv is an orders-shaped file: an int key, an int customer, a date, a priority of five.
fn fd_shadow_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,od,op'
	prios := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	mut x := u64(29)
	for r in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		day := (x >> 33) % 2400
		sb << '${r * 7 + 3},${(x >> 40) % 997},${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02},${prios[(x >> 20) % 5]}'
	}
	return sb.join('\n') + '\n'
}

// cx-core-code#163: a program that binds a VALUE under an operator's or a builtin's name — TPC-H
// q3, q5, q10, q12 … bind `$or`, the orders file's rows — keeps the kernels: the walker never lets
// a binding that holds no function capture a call (eval_call_dispatch's fall-through;
// program-shadow-007/008), so `[or …]`, `[$sum …]`, `[$nth …]` are still the builtins the kernels
// compute. A selection, a filtered sum and a grouping's sum run fused beside such bindings and answer
// the walker's bytes on 1, 3 and 7 workers. A [?def] of the name is the program's own function: the
// walker runs it.
fn test_a_value_bound_under_an_operator_s_name_keeps_the_kernels() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-shadow-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_shadow_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op}]]]'
	values := '[= \$or \$d] [= \$and 2] [= \$not 3] [= \$sum 4] [= \$max 5] [= \$nth 6]'
	fused_cases := {
		'select':     '[?for [in \$o \$d] [where [or [= \$o.op "1-URGENT"] [= \$o.op "2-HIGH"]]] [where [< \$o.od "1995-03-15"]] [yield \$o]]'
		'sum-filter': '[\$sum [?for [in \$o \$d] [where [< \$o.od "1995-03-15"]] [yield \$o.ok]]]'
		'group-sum':  '[?for [in \$o \$d] [where [= \$o.op "1-URGENT"]] [= \$v \$o.ok] [group-by \$o.ck] [yield {ck: \$key, s: [\$sum \$group/v]}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${values} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			// the comprehension's own plan record (the last; the file's load is source :rows)
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: a value bound as \$or / \$sum … sent the comprehension to the walker (source ${pr.source}, fused ${pr.fused})'
		}
	}
	// the program's own `sum`: the walker runs it, never the kernel
	prog := head + "[?def sum (\$xs) 0]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} [\$sum [?for [in \$o \$d] [where [< \$o.od \"1995-03-15\"]] [yield \$o.ok]]]]"
	g_fused_workers = 0
	walk := fd_eval(prog, true)
	assert !walk.starts_with('ERR '), 'the [?def sum] program: ${walk.limit(200)}'
	g_fused_workers = 3
	fused := fd_eval(prog, false)
	assert fused == walk, 'the [?def sum] program: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
}

// cx-core-code#245: a grouping's binding of a bare literal — [= $one 1], [= $c 2.50] — is one value
// for every row, summed or read as the walker binds it; its kernel read field 0's column (fl_vec had no
// literal case), so [$sum $group/one] summed field 0.
fn test_a_bound_literal_is_one_value_a_row() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bound-literal-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'sales.csv')
	os.write_file(path, fd_sales_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {id: [cast \$r.id :int], q: [cast \$r.qty :int], dt: \$r.date, rg: \$r.region, m: \$r.method}]]]'
	cases := {
		'int-sum':     '[?for [in \$o \$d] [where [< \$o.dt "2026-07-01"]] [= \$one 1] [= \$v \$o.q] [group-by \$o.rg] [order-by \$key] [yield {k: \$key, n: [\$sum \$group/one], s: [\$sum \$group/v], c: \$count}]]'
		'decimal-sum': '[?for [in \$o \$d] [= \$c 2.50] [= \$v \$o.q] [group-by \$o.m] [yield {k: \$key, s: [\$sum \$group/c]}]]'
		'read':        '[?for [in \$o \$d] [where [< \$o.q 4]] [= \$z -3] [= \$v \$o.id] [group-by \$o.q] [order-by \$key] [yield {k: \$key, zs: \$group/z}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n"
	for name, q in cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			assert g_plan_runs.last().fused, '${name} on ${workers} workers: the grouping walked'
		}
	}
}


// cx-core-code#163 lever 5 (TPC-H q3, q9, q10, q12, q21 …): a lookup map built by
// `[?for-map [in $o $d] [where …]… [yield-map $o.KEY V]]` over a shaped record list — the
// [where]s a selection's (sf_where_preds), the key an int or text field, V `true`, a field or the
// record — is built from the columns (its plan record says fused): no frame, no pair
// carrier and no duplicate-key map per row. Byte for byte the walker's map on 1, 3 and 7 workers;
// a key yielded twice still refuses as the walker refuses (CXERMAP-DUPKEY), and a value that is
// an expression stays the walker's. Red before: every [?for-map] walked (q3's `$open`, 1.5 M
// orders at SF1).
fn fd_orders_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,od,op,oc'
	prios := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	mut x := u64(17)
	for r in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		day := (x >> 33) % 2400
		date := '${1992 + day / 360}-${(day % 360) / 30 + 1:02}-${day % 30 + 1:02}'
		sb << '${r * 7 + 3},${(x >> 40) % 997},${date},${prios[(x >> 20) % 5]},c${r:07}'
	}
	return sb.join('\n') + '\n'
}

fn test_a_lookup_map_is_built_on_the_columns_as_the_walker_builds_it() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	fused_maps := {
		'set-int':    '[?for-map [in \$o \$d] [where [< \$o.od "1995-03-15"]] [yield-map \$o.ok true]]'
		'field-int':  '[?for-map [in \$o \$d] [yield-map \$o.ok \$o.op]]'
		'record-int': '[?for-map [in \$o \$d] [where [< \$o.od "1995-03-15"]] [yield-map \$o.ok \$o]]'
		'field-text': '[?for-map [in \$o \$d] [where [= \$o.op "1-URGENT"]] [yield-map \$o.oc \$o.ck]]'
		'tree-int':   '[?for-map [in \$o \$d] [where [or [= \$o.op "1-URGENT"] [= \$o.op "2-HIGH"]]] [yield-map \$o.ok true]]'
		'none-kept':  '[?for-map [in \$o \$d] [where [< \$o.od "1900-01-01"]] [yield-map \$o.ok true]]'
		// lever 16: a key that is a tuple of int fields — TPC-H q9's $cost, [yield-map ($x.ps_partkey,
		// $x.ps_suppkey) $x.ps_supplycost] — each entry keyed by the walker's compound key (CKEY-1)
		'tuple-int':   '[?for-map [in \$o \$d] [where [< \$o.od "1995-03-15"]] [yield-map (\$o.ok, \$o.ck) \$o.op]]'
		'tuple-three': '[?for-map [in \$o \$d] [where [= \$o.op "2-HIGH"]] [yield-map (\$o.ck, \$o.ok, \$o.ck) true]]'
	}
	walker_maps := {
		'dup-key':    '[?for-map [in \$o \$d] [yield-map \$o.ck true]]'
		'expr-value': '[?for-map [in \$o \$d] [yield-map \$o.ok [+ \$o.ck 1]]]'
		'expr-key':   '[?for-map [in \$o \$d] [yield-map [+ \$o.ok 1] true]]'
		// a :left join's records: k2 absent (not null) in the rows past ok 1000
		'absent-key':   '[?for-map [in \$r \$j] [yield-map \$r.k2 true]]'
		'absent-value': '[?for-map [in \$r \$j] [yield-map \$r.ok \$r.k2]]'
		// lever 16: a tuple key the kept rows hold twice refuses as the walker refuses; a tuple with a
		// text part stays the walker's
		'tuple-dup':    '[?for-map [in \$o \$d] [yield-map (\$o.ck, \$o.ck) true]]'
		'tuple-text':   '[?for-map [in \$o \$d] [yield-map (\$o.ok, \$o.op) true]]'
	}
	joined := '[= \$s [?for [in \$o \$d] [where [< \$o.ok 1000]] [yield {ok: \$o.ok, k2: \$o.ok}]]] [= \$j [\$join \$d \$s {on: "ok", type: :left, as: :records}]]'
	for name, q in fused_maps {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: the map ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			// the [?for-map]'s plan record (the last comprehension; columnar.md §5.8)
			pr := g_plan_runs.last()
			assert pr.fused, '${name} on ${workers} workers: the map was not built on the columns'
			if name == 'record-int' {
				assert pr.clauses.map('${it.ran}:${it.kernel}') == ['kernel:scan', 'kernel:filter',
					'kernel:map-build']
			}
		}
	}
	for name, q in walker_maps {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv][?lib 'cx-stdlib/strings' as=str]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${joined} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		// no map built on the columns (a fused record's :map-build): the fixture $s, a selection
		// yielding a record of fields, is fused since lever 13, and a map the walker refuses
		// (dup-key) leaves no record, so the run's last record is not always the case's
		assert !g_plan_runs.any(it.fused && it.clauses.any(it.kernel == 'map-build')), '${name}: the columns answered a map the walker builds'
		if name == 'dup-key' {
			assert walk.contains('CXERMAP-DUPKEY'), '${name}: ${walk.limit(200)}'
		}
	}
}

// cx-core-code#163 lever 5b: a [where [$present [$map:get $M $r.F]]] (or its [not …]) over a map
// value M and an int or text field F answers, a chunk at a time, the rows the walker keeps — the
// probe's kind-strict, NFC key identity, a null value present, a missing key absent — in a selection
// and in a lookup map's build; its plan record names the [where] :lookup. A key that is an
// expression, or an M that is no map, stays the walker's.
fn test_a_present_lookup_filters_on_the_columns_as_the_walker_does() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$m [?for-map [in \$o \$d] [where [= \$o.op "1-URGENT"]] [yield-map \$o.ok true]]]' +
		' [= \$t [\$map:put [\$map:put {} "1-URGENT" true] "3-MEDIUM" null]]' +
		' [= \$c [\$map:put [\$map:put [\$map:put {} "c0000007" 1] "c0000100" 2] "c0119999" 3]]' +
		' [= \$k [\$map:put [\$map:put {} "10" true] 17 true]]' +
		' [= \$s [?for [in \$o \$d] [where [< \$o.ok 1000]] [yield {ok: \$o.ok, k2: \$o.ok}]]] [= \$j [\$join \$d \$s {on: "ok", type: :left, as: :records}]]'
	fused_cases := {
		'present-int':   '[?for [in \$o \$d] [where [\$present [\$map:get \$m \$o.ok]]] [yield \$o]]'
		'absent-int':    '[?for [in \$o \$d] [where [not [\$present [\$map:get \$m \$o.ok]]]] [yield \$o]]'
		'cmp-and-probe': '[?for [in \$o \$d] [where [< \$o.od "1995-03-15"]] [where [\$present [\$map:get \$m \$o.ok]]] [yield \$o]]'
		'present-dict':  '[?for [in \$o \$d] [where [\$present [\$map:get \$t \$o.op]]] [yield \$o]]'
		'present-text':  '[?for [in \$o \$d] [where [\$present [\$map:get \$c \$o.oc]]] [yield \$o]]'
		'kind-strict':   '[?for [in \$o \$d] [where [\$present [\$map:get \$k \$o.ok]]] [yield \$o]]'
		'probe-in-map':  '[?for-map [in \$o \$d] [where [< \$o.od "1995-03-15"]] [where [\$present [\$map:get \$m \$o.ok]]] [yield-map \$o.ok \$o.op]]'
	}
	walker_cases := {
		'expr-key':   '[?for [in \$o \$d] [where [\$present [\$map:get \$m [+ \$o.ok 7]]]] [yield \$o]]'
		'not-a-map':  '[?for [in \$o \$d] [where [\$present [\$map:get \$d \$o.ok]]] [yield \$o]]'
		// a :left join's records: k2 absent (not null) in the rows past ok 1000
		'absent-key': '[?for [in \$r \$j] [where [\$present [\$map:get \$m \$r.k2]]] [yield \$r]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused, '${name} on ${workers} workers: the [where] probe was not read on the columns'
			assert pr.clauses.any(it.kernel == 'lookup'), '${name}: the plan names no :lookup (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		// no probe read on the columns (a fused record's :lookup): the fixture $s is fused since
		// lever 13, and a case the walker reads may leave no record of its own
		assert !g_plan_runs.any(it.fused && it.clauses.any(it.kernel == 'lookup')), '${name}: the columns answered a probe the walker reads'
	}
}

// cx-core-code#163 lever 6: a [$map:get $M K] of a map value M whose values are all ints or all
// texts, by an int field or another such lookup, is a kernel column of the grouping pass — a group
// key (TPC-H q5's [$map:get $nat [$map:get $supn $l.l_suppkey]], q10's), a binding the rest sums or
// reads, and an operand of a [where]'s [= A B] or [not [= A B]] beside a field or a literal (q5's
// [= [$map:get $supn …] [$map:get $ordn …]]). M is read once into a table; a row the [where]s keep
// whose key M does not hold, an M of mixed value kinds and an M that is no map stay the walker's.
fn test_a_lookup_is_a_kernel_column_as_the_walker_reads_it() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-col-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$mc [?for-map [in \$o \$d] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$mo [?for-map [in \$o \$d] [yield-map \$o.ok \$o.op]]]' +
		' [= \$half [?for-map [in \$o \$d] [where [< \$o.ok 400000]] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$cp [?for-map [in \$k [\$range 0 1000]] [yield-map \$k [?str "n{\$k}"]]]]' +
		' [= \$mix [\$map:put \$mc 3 "three"]]'
	fused_cases := {
		'key-int':     '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v \$o.ok] [group-by [\$map:get \$mc \$o.ok]] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'key-text':    '[?for [in \$o \$d] [where [>= \$o.od "1994-01-01"]] [= \$v \$o.ok] [group-by [\$map:get \$mo \$o.ok]] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'key-nested':  '[?for [in \$o \$d] [where [\$present [\$map:get \$half \$o.ok]]] [= \$v \$o.ok] [group-by [\$map:get \$cp [\$map:get \$half \$o.ok]]] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'key-pair':    '[?for [in \$o \$d] [where [\$present [\$map:get \$half \$o.ok]]] [= \$v \$o.ok] [group-by ([\$map:get \$cp [\$map:get \$half \$o.ok]], \$o.op)] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'bind-sum':    '[?for [in \$o \$d] [where [< \$o.od "1994-01-01"]] [= \$c [\$map:get \$mc \$o.ok]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/c]}]]'
		'bind-key':    '[?for [in \$o \$d] [= \$c [\$map:get \$cp [\$map:get \$mc \$o.ok]]] [= \$v \$o.ok] [where [< \$o.od "1996-01-01"]] [group-by \$c] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'where-eq':    '[?for [in \$o \$d] [where [\$present [\$map:get \$half \$o.ok]]] [where [= [\$map:get \$half \$o.ok] [\$map:get \$mc \$o.ok]]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'where-field': '[?for [in \$o \$d] [where [< \$o.od "1995-06-01"]] [where [= [\$map:get \$mo \$o.ok] \$o.op]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'where-not':   '[?for [in \$o \$d] [= \$a [\$map:get \$cp [\$map:get \$mc \$o.ok]]] [where [not [= \$a "n7"]]] [where [< \$o.od "1993-06-01"]] [= \$v \$o.ok] [group-by \$a] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
	}
	walker_cases := {
		// rows the [where] keeps past ok 400000: $half holds no entry for them
		'miss-kept':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v \$o.ok] [group-by [\$map:get \$half \$o.ok]] [yield {k: \$key, n: \$count}]]'
		'mixed-vals': '[?for [in \$o \$d] [= \$v \$o.ok] [where [< \$o.od "1995-01-01"]] [group-by [\$map:get \$mix \$o.ok]] [yield {k: \$key, n: \$count}]]'
		'not-a-map':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v \$o.ok] [group-by [\$map:get \$d \$o.ok]] [yield {k: \$key, n: \$count}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: the lookup was not read on the columns (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert !g_plan_runs.last().fused, '${name}: the columns answered a lookup the walker reads'
	}
}
// cx-core-code#163 lever 15: TPC-H q9's [$map:get $cost ($l.l_partkey, $l.l_suppkey)] inside its
// grouping's arithmetic — a lookup by a tuple of int keys (each an int field, an int-valued lookup or
// a binding of one), into a map whose values are all ints, all texts or all decimals of one scale, is
// a kernel column, and arithmetic over a lookup is a kernel term: a kept row whose lookup misses
// leaves the walker the comprehension (the walker's [*] of an absent value is an error, which the
// walker then answers). A tuple with a text part, a map of decimals of two scales and a kept row the
// map does not hold stay the walker's.
fn test_a_tuple_key_lookup_of_decimals_is_a_kernel_column_as_the_walker_reads_it() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-tuple-lookup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$cost [?for-map [in \$o \$d] [where [< \$o.ck 500]] [yield-map (\$o.ok, \$o.ck) [* \$o.ck 0.01]]]]' +
		' [= \$tn [?for-map [in \$o \$d] [yield-map (\$o.ok, \$o.ck) \$o.ck]]]' +
		' [= \$tt [?for-map [in \$o \$d] [yield-map (\$o.ck, \$o.ok) \$o.op]]]' +
		' [= \$md [?for-map [in \$o \$d] [yield-map \$o.ok [* \$o.ck 0.25]]]]' +
		' [= \$mx [\$map:put \$md 3 1.5]]' +
		' [= \$tp [?for-map [in \$o \$d] [yield-map (\$o.ok, \$o.op) 1.00]]]'
	fused_cases := {
		// q9's shape: the tuple lookup's decimal times a field, inside a difference, summed per group
		'q9-shape':   '[?for [in \$o \$d] [where [< \$o.ck 500]] [= \$amt [- [* \$o.ck 1.10] [* [\$map:get \$cost (\$o.ok, \$o.ck)] 2]]] [group-by \$o.op] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/amt]}]]'
		'tuple-int':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v [\$map:get \$tn (\$o.ok, \$o.ck)]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'tuple-key':  '[?for [in \$o \$d] [where [< \$o.od "1994-01-01"]] [= \$v \$o.ok] [group-by [\$map:get \$tt (\$o.ck, \$o.ok)]] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'dec-int-key': '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v [+ [\$map:get \$md \$o.ok] 1]] [group-by \$o.op] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v]}]]'
	}
	walker_cases := {
		// kept rows with ck 500 and past: $cost holds no entry for them, and [*] of the absent errs
		'miss-kept':  '[?for [in \$o \$d] [where [< \$o.ck 600]] [= \$amt [* [\$map:get \$cost (\$o.ok, \$o.ck)] 2]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/amt]}]]'
		'mixed-scale': '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v [\$map:get \$mx \$o.ok]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'text-part':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$v [\$map:get \$tp (\$o.ok, \$o.op)]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/v]}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: the grouping walked (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		// no grouping answered on the columns (a fused record over the list that builds no map: the
		// fixtures' maps carry :map-build); a case the walker answers may leave no record of its own
		assert !g_plan_runs.any(it.fused && it.source == 'list' && !it.clauses.any(it.kernel == 'map-build')), '${name}: the columns answered a grouping the walker reads'
	}
}

// cx-core-code#163 lever 7: a grouping whose rest after the barrier holds a [limit], [take] or [drop]
// (TPC-H q3, q10, q18, q21: [order-by …] [limit N]) takes the grouped pass, and the counts truncate
// its answer as the walker's buffered path truncates it: each evaluated once before the pass, then
// applied to the yields (repeated counts the minimum, drops the sum). A count that is no
// non-negative integer is the walker's refusal, the same error on both paths.
fn test_a_grouping_with_a_limit_takes_the_grouped_pass_as_the_walker_truncates() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-limit-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3] [= \$n 4]'
	maps := '[= \$m [?for-map [in \$o \$d] [where [< \$o.od "1995-03-15"]] [yield-map \$o.ok \$o]]]'
	fused_cases := {
		'order-limit':  '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [= \$s [\$sum \$group/v]] [order-by \$s desc] [limit 10] [yield {k: \$key, s: \$s}]]'
		'limit-zero':   '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.op] [order-by \$key] [limit 0] [yield {k: \$key, n: \$count}]]'
		'limit-bound':  '[?for [in \$o \$d] [where [>= \$o.od "1993-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [order-by \$count desc \$key] [limit \$n] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'take-drop':    '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [order-by \$key] [drop 3] [take 5] [limit 7] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'no-order':     '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [limit 25] [yield {k: \$key, n: \$count}]]'
		'q3-shape':     '[?for [in \$l \$d] [where [> \$l.od "1993-03-15"]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$rev [* \$l.ck 3]] [group-by \$l.ok] [= \$o [\$map:get \$m \$key]] [= \$revenue [\$sum \$group/rev]] [order-by \$revenue desc \$o.od] [limit 10] [yield {ok: \$key, revenue: \$revenue, od: \$o.od, op: \$o.op}]]'
	}
	err_cases := {
		'limit-negative': '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [order-by \$key] [limit -1] [yield {k: \$key}]]'
		'limit-text':     '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by \$o.ck] [order-by \$key] [limit "3"] [yield {k: \$key}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: the grouping walked (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in err_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
	}
}
// cx-core-code#163 lever 8: a lookup map whose [yield-map] value is a lookup — [$map:get $M K] of a
// map of int or text values by an int field or another such lookup (TPC-H q5's
// [yield-map $o.o_orderkey [$map:get $custn $o.o_custkey]], q7's, q9's) — is built on the columns as
// the walker builds it, its values read a chunk at a time through the lookup's table (lever 6); a
// kept row whose key the value's map lacks stays the walker's.
fn test_a_lookup_map_with_a_lookup_value_is_built_on_the_columns() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-lookup-value-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$mc [?for-map [in \$o \$d] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$mo [?for-map [in \$o \$d] [yield-map \$o.ok \$o.op]]]' +
		' [= \$half [?for-map [in \$o \$d] [where [< \$o.ok 400000]] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$cp [?for-map [in \$k [\$range 0 1000]] [yield-map \$k [?str "n{\$k}"]]]]' +
		' [= \$cn [?for-map [in \$k [\$range 0 1000]] [where [< \$k 500]] [yield-map \$k [* \$k 3]]]]'
	fused_cases := {
		'int-value':    '[?for-map [in \$o \$d] [where [< \$o.od "1995-01-01"]] [yield-map \$o.ok [\$map:get \$mc \$o.ok]]]'
		'text-value':   '[?for-map [in \$o \$d] [yield-map \$o.ok [\$map:get \$mo \$o.ok]]]'
		'nested-value': '[?for-map [in \$o \$d] [where [\$present [\$map:get \$half \$o.ok]]] [yield-map \$o.ok [\$map:get \$cp [\$map:get \$half \$o.ok]]]]'
		'q5-ordn':      '[?for-map [in \$o \$d] [where [>= \$o.od "1994-01-01"]] [where [< \$o.od "1995-01-01"]] [where [\$present [\$map:get \$cn \$o.ck]]] [yield-map \$o.ok [\$map:get \$cn \$o.ck]]]'
	}
	walker_cases := {
		// rows past ok 400000: $half holds no entry for them, so the value is absent
		'miss-kept':  '[?for-map [in \$o \$d] [yield-map \$o.ok [\$map:get \$half \$o.ok]]]'
		'expr-value': '[?for-map [in \$o \$d] [yield-map \$o.ok [+ \$o.ck 1]]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused, '${name} on ${workers} workers: the map was built by the walker'
			assert pr.clauses.any(it.kernel == 'map-build'), '${name}: the plan names no :map-build (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert !g_plan_runs.last().fused, '${name}: the columns built a map the walker builds'
	}
}
// cx-core-code#163 lever 9: a grouping's [where] that orders two kernel operands — [< A B], [<= A B],
// [> A B], [>= A B], [!= A B] (or [= A B]) of two fields (TPC-H q12's, q21's, q4's
// [< $l.l_commitdate $l.l_receiptdate]), or of a lookup and a field, a literal or another lookup
// (q21's [> [$map:get $supps $l.l_orderkey] 1]) — keeps the rows the walker keeps: ints by value,
// texts by code point as the selection orders them; operands of two kinds stay the walker's.
fn test_a_grouping_where_orders_two_operands_as_the_walker_does() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cmp-order-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$mc [?for-map [in \$o \$d] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$md [?for-map [in \$k [\$range 0 1000]] [yield-map \$k [?str "19{[+ 90 [% \$k 9]]}-06-15"]]]]' +
		' [= \$cp [?for-map [in \$k [\$range 0 1000]] [yield-map \$k [?str "n{\$k}"]]]]'
	fused_cases := {
		'field-lt-field':   '[?for [in \$o \$d] [where [< \$o.ck \$o.ok]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'field-ge-field':   '[?for [in \$o \$d] [where [>= [\$map:get \$md \$o.ck] \$o.od]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'text-gt-lookup':   '[?for [in \$o \$d] [where [> \$o.od [\$map:get \$md \$o.ck]]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'lookup-gt-lit':    '[?for [in \$o \$d] [where [> [\$map:get \$mc \$o.ok] 500]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'lookup-ne-field':  '[?for [in \$o \$d] [where [!= [\$map:get \$mc \$o.ok] \$o.ck]] [where [< \$o.od "1994-01-01"]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'not-le':           '[?for [in \$o \$d] [where [not [<= \$o.ck 300]]] [where [< [\$map:get \$mc \$o.ok] \$o.ok]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'q12-shape':        '[?for [in \$o \$d] [where [or [= \$o.op "1-URGENT"] [= \$o.op "2-HIGH"]]] [where [< \$o.ck \$o.ok]] [where [>= \$o.od "1994-01-01"]] [group-by \$o.op] [order-by \$key] [yield {k: \$key, n: \$count}]]'
		'q21-shape':        '[?for [in \$o \$d] [where [> \$o.od [\$map:get \$md \$o.ck]]] [where [> [\$map:get \$mc \$o.ok] 100]] [where [!= [\$map:get \$mc \$o.ok] 7]] [group-by [\$map:get \$cp [\$map:get \$mc \$o.ok]]] [order-by \$count desc \$key] [yield {k: \$key, n: \$count}]]'
	}
	walker_cases := {
		'mixed-kinds': '[?for [in \$o \$d] [where [< \$o.ok \$o.od]] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: the grouping walked (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
		assert !g_plan_runs.last().fused, '${name}: the columns ordered operands of two kinds'
	}
}
// cx-core-code#163 lever 10: a [$str:slice $r.F START END] of a text field by two int literals
// (cx-stdlib/strings' slice through its import alias, not rebound) is a text kernel — as a group key
// item (TPC-H q7's [group-by ($sn, $cn, [$str:slice $l.l_shipdate 1 4])]) and as a lookup map's
// [yield-map] value (q8's $ordy, q9's $oyear) — each distinct text sliced once as the walker slices
// it: 1-based, both ends inclusive, by code point, the bounds clamped. Bounds that are not
// literals, or a field that is no text, stay the walker's.
fn test_a_text_slice_is_a_kernel_as_the_walker_slices() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-str-slice-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$mc [?for-map [in \$o \$d] [yield-map \$o.ok \$o.ck]]]' +
		' [= \$cp [?for-map [in \$k [\$range 0 1000]] [yield-map \$k [?str "n{[% \$k 7]}"]]]]'
	fused_cases := {
		'key-year':      '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by [\$str:slice \$o.od 1 4]] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/v]}]]'
		'key-pair':      '[?for [in \$o \$d] [where [>= \$o.od "1993-01-01"]] [= \$v \$o.ok] [group-by (\$o.op, [\$str:slice \$o.od 6 7])] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'key-q7':        '[?for [in \$o \$d] [where [< \$o.od "1997-01-01"]] [= \$cn [\$map:get \$cp [\$map:get \$mc \$o.ok]]] [where [not [= \$cn "n3"]]] [= \$v \$o.ok] [group-by (\$cn, [\$str:slice \$o.od 1 4])] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v]}]]'
		'key-utf8':      '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by [\$str:slice \$o.oc 1 5]] [yield {k: \$key, n: \$count}]]'
		'key-clamped':   '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by ([\$str:slice \$o.op 3 100], [\$str:slice \$o.op 5 2], [\$str:slice \$o.op 0 1])] [yield {k: \$key, n: \$count}]]'
		'map-year':      '[?for-map [in \$o \$d] [yield-map \$o.ok [\$str:slice \$o.od 1 4]]]'
		'map-year-kept': '[?for-map [in \$o \$d] [where [>= \$o.od "1995-01-01"]] [where [<= \$o.od "1996-12-31"]] [yield-map \$o.ok [\$str:slice \$o.od 1 4]]]'
	}
	walker_cases := {
		'bound-field': '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$v \$o.ok] [group-by [\$str:slice \$o.od 1 [% \$o.ck 5]]] [yield {k: \$key, n: \$count}]]'
		'int-field':   '[?for-map [in \$o \$d] [yield-map \$o.ok [\$str:slice \$o.ck 1 2]]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused, '${name} on ${workers} workers: the slice walked (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
		assert !g_plan_runs.last().fused, '${name}: the columns sliced what the walker slices'
	}
}
// cx-core-code#163 lever 11: a grouping's binding [= $x [?if COND [then A] [else B]]] — COND an
// and / or / not of comparisons of kernel operands (lever 9: fields, lookups, bindings of those,
// literals), A and B kernel terms of one kind and scale (int or decimal literals, fields, bindings) —
// and arithmetic over one (TPC-H q12's $hi = [?if [or [= $p "1-URGENT"] [= $p "2-HIGH"]] [then 1]
// [else 0]] and $lo = [- 1 [?if …]]) is a kernel column, each row's branch chosen as the walker
// chooses it. Lever 14: decimal branches of two scales are a kernel column too, each row's decimal
// at its own scale (the walker's eval_if answer), so a group's $sum answers at the widest scale its
// own rows took and [$max …] or a $group/X list each row's own decimal. Branches of
// two kinds, a COND that is no comparison, and an [?if] without an [else] stay the walker's.
fn test_a_conditional_binding_is_a_kernel_column_as_the_walker_chooses() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-if-kernel-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'orders.csv')
	os.write_file(path, fd_orders_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], od: \$r.od, op: \$r.op, oc: \$r.oc}]]] [= \$or \$d] [= \$not 3]'
	maps := '[= \$mo [?for-map [in \$o \$d] [yield-map \$o.ok \$o.op]]]'
	fused_cases := {
		'q12-shape':   '[?for [in \$o \$d] [where [< \$o.od "1996-01-01"]] [= \$p [\$map:get \$mo \$o.ok]] [= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]] [= \$lo [- 1 [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]]] [group-by \$o.ck] [order-by \$key] [yield {k: \$key, hi: [\$sum \$group/hi], lo: [\$sum \$group/lo]}]]'
		'field-cond':  '[?for [in \$o \$d] [where [>= \$o.od "1994-01-01"]] [= \$b [?if [< \$o.ck 500] [then \$o.ok] [else 0]]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/b]}]]'
		'not-and':     '[?for [in \$o \$d] [= \$b [?if [not [and [>= \$o.ck 100] [< \$o.ck 900]]] [then 3] [else -2]]] [where [< \$o.od "1995-06-01"]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/b], n: \$count}]]'
		'two-fields':  '[?for [in \$o \$d] [where [< \$o.od "1997-01-01"]] [= \$b [?if [< \$o.ck \$o.ok] [then \$o.ck] [else \$o.ok]]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/b]}]]'
		'decimal':     '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1.50] [else 0.25]]] [group-by \$o.op] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/b]}]]'
		// a binding of a bare literal: one value for every row (its kernel read field 0's column)
		'const-binding': '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$one 1] [= \$v \$o.ok] [group-by \$o.op] [yield {k: \$key, n: [\$sum \$group/one], s: [\$sum \$group/v]}]]'
		// lever 14: decimal branches of two scales — summed, each group's
		// sum at the widest scale its own rows took (the walker's +): a group of one branch keeps that
		// branch's scale (mixed-scale: 3-MEDIUM sums at scale 3, the rest at 2), a group of both the
		// wider (mixed-both), and TPC-H q8's shape [?if … [then $vol] [else 0.00]] beside $vol's sum
		'mixed-scale': '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1.500] [else 0.25]]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/b]}]]'
		'mixed-both':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1.500] [else 0.25]]] [group-by [\$str:slice \$o.od 1 4]] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/b], n: \$count}]]'
		'q8-shape':    '[?for [in \$o \$d] [where [< \$o.od "1997-01-01"]] [= \$vol [* \$o.ck 0.0001]] [= \$br [?if [= [\$map:get \$mo \$o.ok] "2-HIGH"] [then \$vol] [else 0.00]]] [group-by [\$str:slice \$o.od 1 4]] [order-by \$key] [yield {k: \$key, br: [\$sum \$group/br], v: [\$sum \$group/vol]}]]'
		// read any other way the group's column holds each row's decimal at its own scale, as the walker
		// reads it: [$max …] (mixed-max) and the $group/b list (mixed-list)
		'mixed-max':   '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1.500] [else 0.25]]] [group-by [\$str:slice \$o.od 1 4]] [yield {k: \$key, m: [\$max \$group/b]}]]'
		'mixed-list':  '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1.500] [else 0.25]]] [group-by \$o.ck] [yield {k: \$key, bs: \$group/b}]]'
	}
	walker_cases := {
		'no-else':     '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if [= \$o.op "3-MEDIUM"] [then 1]]] [group-by \$o.op] [yield {k: \$key, n: \$count}]]'
		'truthy-cond': '[?for [in \$o \$d] [where [< \$o.od "1995-01-01"]] [= \$b [?if \$o.ck [then 1] [else 0]]] [group-by \$o.op] [yield {k: \$key, s: [\$sum \$group/b]}]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n"
	for name, q in fused_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			pr := g_plan_runs.last()
			assert pr.fused && pr.source == 'list', '${name} on ${workers} workers: the grouping walked (${pr.clauses.map(it.kernel)})'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${maps} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		g_fused_workers = 3
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
		assert !g_plan_runs.last().fused, '${name}: the columns chose a branch the walker chooses'
	}
}

// cx-core-code#163 lever 12: a grouping's [$count [$distinct $group/X]] over an int column is an
// aggregate kernel, and a tuple yield of the aggregate outputs — TPC-H q21's
// [?to-map [?for … [= $s $l.l_suppkey] [group-by $l.l_orderkey] [yield ($key, [$count [$distinct $group/s]])]]] —
// is answered one sequence per group: the walker's rows, with no frame per group.
fn test_a_count_of_distinct_values_is_an_aggregate_kernel() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ndistinct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'sales.csv')
	os.write_file(path, fd_sales_csv(120000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '[= \$d [?for [in \$r \$x] [yield {id: [cast \$r.id :int], q: [cast \$r.qty :int], dd: [cast [\$str:slice \$r.date 9 10] :int], sk: [cast [\$str:slice \$r.sku 5 9] :int], gk: [+ [* [cast [\$str:slice \$r.date 9 10] :int] 64] [cast \$r.qty :int]], rg: \$r.region, m: \$r.method, f: [cast \$r.qty :float]}]]]'
	// the aggregate kernels answer these
	agg_cases := {
		'tuple':      '[?for [in \$o \$d] [= \$s \$o.dd] [group-by \$o.q] [yield (\$key, [\$count [\$distinct \$group/s]])]]'
		'to-map':     '[?to-map [?for [in \$o \$d] [= \$s \$o.dd] [group-by \$o.q] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'
		'where-text': '[?for [in \$o \$d] [where [> \$o.dd 14]] [= \$s \$o.q] [group-by \$o.rg] [yield (\$key, [\$count [\$distinct \$group/s]], \$count)]]'
		'map-yield':  '[?for [in \$o \$d] [= \$s \$o.dd] [= \$v \$o.q] [group-by \$o.m] [yield {k: \$key, n: [\$count [\$distinct \$group/s]], t: [\$sum \$group/v]}]]'
		'many':       '[?for [in \$o \$d] [= \$s \$o.sk] [group-by \$o.gk] [yield (\$key, [\$count [\$distinct \$group/s]])]]'
		'singletons': '[?to-map [?for [in \$o \$d] [= \$s \$o.sk] [group-by \$o.id] [yield (\$key, [\$count [\$distinct \$group/s]])]]]'
	}
	// the walker's (or the grouped pass's): a float column's distinct values, a distinct list
	walker_cases := {
		'float-distinct': '[?for [in \$o \$d] [= \$s \$o.f] [group-by \$o.q] [yield (\$key, [\$count [\$distinct \$group/s]])]]'
		'distinct-list':  '[?for [in \$o \$d] [= \$s \$o.dd] [group-by \$o.q] [yield (\$key, [\$distinct \$group/s])]]'
	}
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n"
	for name, q in agg_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before := g_fused_agg_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)} (${fd_first_diff(fused,
				walk)})'
			assert g_fused_agg_runs > before, '${name} on ${workers} workers: the aggregate kernels did not answer'
		}
	}
	for name, q in walker_cases {
		prog := head + "[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] ${load} ${q}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(200)}'
		g_fused_workers = 3
		before := g_fused_agg_runs
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(80)} differs from the walker\'s ${walk.limit(80)}'
		assert g_fused_agg_runs == before, '${name}: the aggregate kernels answered'
	}
}

// cx pivots [join] (cx-core-code#251 perf): an inner [join] before the barrier, over a shaped record
// list whose join key is a unique int column, runs in the grouped pass over the probe's chunks: the
// key column hashed once to its rows, each joined field read as a lookup column by the row's key,
// the rows with no match dropped before the key and sum kernels read them, and each group's
// representative bound to its first row's match. Every shape answers byte for byte the walker's on
// 1, 3 and 7 workers; a duplicate build key, a left join or a key that is no int column stays the
// walker's (no fused pass runs for it).
fn test_an_inner_join_before_the_barrier_runs_in_the_grouped_pass_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-list-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_csv(fd_rows)) or { panic(err) }
	mut side := ['k,w,t,g']
	for k in 1 .. 91 {
		side << '${k},${k * 3},t${k % 7},${k % 5}'
	}
	sp := os.join_path(dir, 'side.csv')
	os.write_file(sp, side.join('\n') + '\n') or { panic(err) }
	dp := os.join_path(dir, 'dup.csv')
	os.write_file(dp, (side.join('\n') + '\n5,999,t9,1\n')) or { panic(err) }
	hp := os.join_path(dir, 'h.csv')
	os.write_file(hp, 'g,name\n0,north\n1,south\n2,east\n3,west\n4,central\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := '${fd_load} [= \$e [?for [in \$r \$y] [yield {k: [cast \$r.k :int], w: [cast \$r.w :int], t: \$r.t, g: [cast \$r.g :int]}]]] [= \$u [?for [in \$r \$z] [yield {k: [cast \$r.k :int], w: [cast \$r.w :int], t: \$r.t, g: [cast \$r.g :int]}]]] [= \$h [?for [in \$r \$hh] [yield {g: [cast \$r.g :int], name: \$r.name}]]]'
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]] [= \$y [\$csv:rows [\$io:open '${sp}' \"r\"]]] [= \$z [\$csv:rows [\$io:open '${dp}' \"r\"]]] [= \$hh [\$csv:rows [\$io:open '${hp}' \"r\"]]] ${load} "
	shapes := {
		// an int field summed through \$group and a text field as the key; rows of id4 91..100 match nothing
		'join-int-text-key': '[?for [in \$r \$d] [join \$e on [= \$r.id4 \$j.k] as=j] [= \$v1 \$r.v1] [= \$w \$j.w] [group-by \$j.t] [yield {t: \$key, n: \$count, s: [\$sum \$group/v1], w: [\$sum \$group/w]}]]'
		// two joins, the second keyed by the first's field; a [where] on the second's text; the rest
		// reads the first's record of each group's first row
		'join-chain':        '[?for [in \$r \$d] [join \$e on [= \$r.id4 \$j.k] as=j] [join \$h on [= \$j.g \$n.g] as=n] [where [!= \$n.name "east"]] [= \$v1 \$r.v1] [group-by (\$r.id1, \$n.name)] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/v1], \$j.t, \$j.w)]]'
		// a [where] on the probe before the join and one comparing a joined int with a probe field after it
		// a selection with a join: the rows a joined field keeps, as a list the next grouping reads
		'join-select':       '[?let [= \$s [?for [in \$r \$d] [where [< \$r.v2 9]] [join \$e on [= \$r.id4 \$j.k] as=j] [where [= \$j.t "t3"]] [yield \$r]]] [?for [in \$r \$s] [= \$v1 \$r.v1] [group-by \$r.id1] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/v1])]]]'
		// a [join] after the barrier, keyed by \$key: the rest runs it per group (the walker's hash)
		'join-after-group':  '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id4] [join \$e on [= \$key \$j.k] as=j] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/v1], \$j.t)]]'
		'join-where':        '[?for [in \$r \$d] [where [< \$r.v2 9]] [join \$e on [= \$r.id5 \$j.k] as=j] [where [= \$j.g \$r.v1]] [= \$t \$j.t] [group-by \$r.id2] [order-by \$key] [yield {id2: \$key, n: \$count, ts: [\$distinct \$group/t]}]]'
	}
	walker_only := {
		'join-dup-key': '[?for [in \$r \$d] [join \$u on [= \$r.id4 \$j.k] as=j] [= \$w \$j.w] [group-by \$j.t] [yield {t: \$key, n: \$count, w: [\$sum \$group/w]}]]'
		'join-left':    '[?for [in \$r \$d] [join \$e on [= \$r.id4 \$j.k] as=j left=true] [= \$v1 \$r.v1] [group-by \$r.id1] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]'
		'join-text-on': '[?for [in \$r \$d] [join \$e on [= \$r.id1 \$j.t] as=j] [= \$v1 \$r.v1] [group-by \$r.id2] [yield {id2: \$key, n: \$count}]]'
	}
	for name, q in shapes {
		prog := head + q + ']'
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			r0 := g_fused_list_join_runs
			fused := fd_eval(prog, false)
			assert fused == walk, '${name} on ${workers} workers: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
			assert g_fused_list_join_runs == r0 + 1, '${name} on ${workers} workers: the join did not run in the grouped pass'
		}
	}
	for name, q in walker_only {
		prog := head + q + ']'
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		r0 := g_fused_list_join_runs
		fused := fd_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
		assert g_fused_list_join_runs == r0, '${name}: the grouped pass took a join it must leave the walker'
	}
	g_fused_workers = 0
}

// cx-core-code#263 (cx pivots null handling): over a column with null cells — some groups with a
// few nulls, the 'n' groups of nulls only — every aggregate answers as the walker does: $sum,
// $min, $max, $avg and $distinct leave the nulls out and answer null over a group of nulls only,
// $count counts the rows and [$count-nonnull $group/v] the rows whose v is not null, and
// [$fill]/[$coalesce] in a binding and a yield read the same cells. The same rows from the fused
// passes as from the walker, the column order included.
fn test_a_nullable_column_under_every_aggregate_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-nulls263-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	rows := 20000
	mut sb := []string{cap: rows + 1}
	sb << 'g,h,c,v,w'
	mut x := u64(263)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		x = x * 6364136223846793005 + 1442695040888963407
		q := x >> 33
		vnull := q % 10 == 3
		wnull := (q / 10) % 10 == 7
		v := if vnull { '' } else { '${r % 1000}' }
		w := if wnull { '' } else { '${f64(r % 1000003) / 7.0:.6f}' }
		h := if vnull { 'n' } else { 'h${r % 3}' }
		sb << 'id${r % 50:02},${h},${i % 17},${v},${w}'
	}
	path := os.join_path(dir, 'nulls.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := "[= \$d [?for [in \$r \$x] [yield {g: \$r.g, h: \$r.h, c: [cast \$r.c :int], v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [?if [= \$r.w ''] [then null] [else [cast \$r.w :float]]]}]]]"
	cases := {
		'sum':           '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v]}]]'
		'min-max':       '[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.g] [order-by \$key] [yield {g: \$key, lo: [\$min \$group/v], hi: [\$max \$group/w]}]]'
		'avg':           '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [order-by \$key] [yield {g: \$key, a: [\$avg \$group/v]}]]'
		'distinct':      '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.g] [order-by \$key] [yield {g: \$key, nd: [\$count [\$distinct \$group/v]]}]]'
		'count-nonnull': '[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.g] [order-by \$key] [yield {g: \$key, n: \$count, nv: [\$count-nonnull \$group/v], nw: [\$count-nonnull \$group/w]}]]'
		'nulls-only':    '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.h] [order-by \$key] [yield {h: \$key, n: \$count, nn: [\$count-nonnull \$group/v], s: [\$sum \$group/v], lo: [\$min \$group/v], hi: [\$max \$group/v], a: [\$avg \$group/v], d: [\$distinct \$group/v]}]]'
		'fill':          '[?for [in \$r \$d] [= \$v0 [\$fill \$r.v 0]] [= \$c \$r.c] [group-by \$r.g] [order-by \$key] [yield {g: \$key, s0: [\$sum \$group/v0], s: [\$sum \$group/c]}]]'
		'coalesce':      '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.h] [order-by \$key] [yield {h: \$key, lo: [\$coalesce [\$min \$group/v] -1], f: [\$fill [\$max \$group/v] -1]}]]'
	}
	for name, c in cases {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c}]"
		walk := fd_eval(prog, true)
		fused := fd_eval(prog, false)
		assert !walk.starts_with('ERR ') && !walk.contains('cx-err:'), '${name}: ${walk[..int_min(walk.len, 400)]}'
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		if name == 'nulls-only' {
			assert walk.contains('{h: n, n: '), '${name}: the group of nulls only is answered: ${walk[..int_min(walk.len, 300)]}'
			assert walk.contains('nn: 0, s: null, lo: null, hi: null, a: null, d: null}'), '${name}: a group of nulls only answers null: ${walk[..int_min(walk.len, 400)]}'
		}
	}
}

// cx-core-code#263 (cx pivots null handling), the fused path: "keeps a non-null count per group
// where an aggregate needs it to tell no values from zero". $sum, $min and $max over a column with
// null cells are answered by the aggregate kernels — an int column only summed by its per-range
// fold and its non-null count, every other read column laid out with its cells' validity — and a
// group of nulls only answers null, as the walker does. On one worker and on several (the range
// pass), and over many groups (the partitioned pass); the same rows as the walker, column order
// included. An [order-by] on an aggregate that answers null leaves the comprehension to the walker.
fn test_the_aggregate_kernels_keep_a_non_null_count_per_group() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-nn263-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	rows := 30000
	mut sb := []string{cap: rows + 1}
	sb << 'g,h,k,c,v,w'
	mut x := u64(2263)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		x = x * 6364136223846793005 + 1442695040888963407
		q := x >> 33
		vnull := q % 10 == 3
		wnull := (q / 10) % 10 == 7 || vnull
		v := if vnull { '' } else { '${i64(r % 1000) - 400}' }
		w := if wnull { '' } else { '${f64(r % 1000003) / 7.0:.6f}' }
		h := if vnull { 'n' } else { 'h${r % 3}' }
		sb << 'id${r % 50:02},${h},k${r % 9000},${i % 17},${v},${w}'
	}
	path := os.join_path(dir, 'nn.csv')
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	load := "[= \$d [?for [in \$r \$x] [yield {g: \$r.g, h: \$r.h, k: \$r.k, c: [cast \$r.c :int], v: [?if [= \$r.v ''] [then null] [else [cast \$r.v :int]]], w: [?if [= \$r.w ''] [then null] [else [cast \$r.w :float]]]}]]]"
	// name -> (program, the kernels answer it)
	cases := {
		'isum':        ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.h] [order-by \$key] [yield {h: \$key, n: \$count, s: [\$sum \$group/v]}]]', 'agg']
		'laid-out':    ['[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.h] [order-by \$key] [yield {h: \$key, s: [\$sum \$group/v], lo: [\$min \$group/v], hi: [\$max \$group/v], sw: [\$sum \$group/w], lw: [\$min \$group/w], hw: [\$max \$group/w]}]]', 'agg']
		'by-g':        ['[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.g] [yield {g: \$key, n: \$count, s: [\$sum \$group/v], hi: [\$max \$group/w]}]]', 'agg']
		'tuple':       ['[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by (\$r.g, \$r.h)] [yield {key: \$key, s: [\$sum \$group/v], lo: [\$min \$group/w]}]]', 'agg']
		'many':        ['[?for [in \$r \$d] [= \$v \$r.v] [= \$w \$r.w] [group-by \$r.k] [yield {k: \$key, s: [\$sum \$group/v], hi: [\$max \$group/v], sw: [\$sum \$group/w]}]]', 'agg']
		'order-null':  ['[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.h] [order-by [\$sum \$group/v]] [yield {h: \$key, s: [\$sum \$group/v]}]]', 'walker']
	}
	for name, c in cases {
		prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      ${load}\n  ${c[0]}]"
		g_fused_workers = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('cx-err:'), '${name}: ${walk[..int_min(walk.len, 400)]}'
		if name in ['isum', 'laid-out'] {
			assert walk.contains('{h: n, '), '${name}: the group of nulls only is answered: ${walk[..int_min(walk.len, 300)]}'
			assert walk.contains(' s: null'), '${name}: a group of nulls only sums to null: ${walk[..int_min(walk.len, 400)]}'
		}
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			fused := fd_eval(prog, false)
			ran := g_fused_agg_runs > before_agg
			assert fused == walk, '${name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			if c[1] == 'agg' {
				assert ran, '${name} on ${workers} workers: the aggregate kernels did not answer'
			}
		}
	}
}

// cx-core-code#262 (cx pivots projection): [select …] and [rename …] on the yielded record — a
// plain and a grouped [?for], an [order-by] on a field the select drops — answer the same rows
// from the fused passes as from the walker, the columns in the same order (the string compares
// the order too).
fn test_select_and_rename_answer_as_the_walker_with_the_same_column_order() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-proj262-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_csv(fd_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := {
		'select':         '[?for [in \$r \$d] [where [> \$r.v1 3]] [select v3 id1 v1] [yield \$r]]'
		'rename':         '[?for [in \$r \$d] [where [= \$r.id4 7]] [rename id1 key v1 amount] [yield \$r]]'
		'grouped':        '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [order-by \$key] [select s id1] [rename s total] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]'
		'grouped-agg':    '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id2] [select mx n] [yield {id2: \$key, n: \$count, mx: [\$max \$group/v3], s: [\$sum \$group/v1]}]]'
		'order-dropped':  '[?for [in \$r \$d] [where [< \$r.id4 3]] [order-by \$r.v3 desc] [select id1 id2] [yield \$r]]'
	}
	for name, c in cases {
		prog := fd_program(path, FdCase{ name: name, query: c, list: true })
		walk := fd_eval(prog, true)
		fused := fd_eval(prog, false)
		assert !walk.starts_with('ERR ') && !walk.contains('cx-err:'), '${name}: ${walk[..int_min(walk.len, 400)]}'
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
	}
}

// cx-core-code#262 (cx pivots projection), the fused path: "applies the projection when it builds
// the output record, with no second pass". A grouped comprehension the aggregate kernels answer
// keeps its answer in columns: [select …] / [rename …] pick, order and name the answer's columns
// (g_projected_columns), no record rebuilt; the same rows as the walker, columns in the same order.
// A select that names a field the records do not carry is the walker's error on both sides.
fn test_a_projection_names_the_kernels_answer_columns_with_no_second_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-projcol262-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'g1.csv')
	os.write_file(path, fd_csv(fd_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := {
		'grouped':     '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [order-by \$key] [select s id1] [rename s total] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]'
		'grouped-agg': '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id2] [select mx n] [yield {id2: \$key, n: \$count, mx: [\$max \$group/v3], s: [\$sum \$group/v1]}]]'
		'rename-only': '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id3] [rename v3 mean id3 who] [yield {id3: \$key, v3: [\$math:mean \$group/v3]}]]'
		'two-selects': '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [select s n id1] [select id1 s] [yield {id1: \$key, n: \$count, s: [\$sum \$group/v1]}]]'
	}
	for name, c in cases {
		prog := fd_program(path, FdCase{ name: name, query: c, list: true })
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('cx-err:'), '${name}: ${walk[..int_min(walk.len, 400)]}'
		before_agg := g_fused_agg_runs
		before_cols := g_projected_columns
		fused := fd_eval(prog, false)
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		assert g_fused_agg_runs > before_agg, '${name}: the aggregate kernels did not answer'
		assert g_projected_columns > before_cols, '${name}: the projection rebuilt the records (a second pass)'
	}
	bad := fd_program(path, FdCase{ name: 'unknown', query: '[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id1] [select s nope] [yield {id1: \$key, s: [\$sum \$group/v1]}]]', list: true })
	wb := fd_eval(bad, true)
	fb := fd_eval(bad, false)
	assert wb.contains("[select] names 'nope'"), 'unknown: ${wb[..int_min(wb.len, 300)]}'
	assert wb == fb, 'unknown: the fused answer differs from the walker\'s'
}
