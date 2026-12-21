module code

import os

// fused_unnest_test.v — https://github.com/cx-home/cx-core-code/issues/339 piece P7 fa-unnest
// (LEVERS U1, H2O g8 at one core: the outer comprehension over the 100,000 groups, 25.5 % of g8's
// samples): a comprehension of two generators whose first walks a shaped record list — a fused
// grouping written in place (H2O g1q8) or a name bound to one — and whose second walks one list
// field of that record,
//
//   [?for [in $g <shaped record list>] [in $v $g.top] [yield {id6: $g.id6, largest_v3: $v}]]
//
// yielding a record of plain fields of $g and of $v, answers its columns directly: each $g.K
// gathered at the record of every item, the items of the list column in row order — no record per
// group, no binding per item. The answers are the walker's, byte for byte, at one worker and at
// several; with the switch off (CX_FA_UNNEST=0 / g_fa_unnest_off) the walker runs it.
// g_fa_unnest_runs counts the comprehensions it answered.

fn fun_csv(rows int, ids int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id6,k2,v1,v3'
	mut x := u64(339007)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for k in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		mut v3 := '${f64(r[2] % 10000000) / 100000.0:.6f}'
		if i % 7 == 3 {
			v3 = '${f64(r[0] % 50):.1f}'
		}
		sb << '${r[0] % u64(ids) + 1},${r[0] % 2},${r[1] % 5 + 1},${v3}'
	}
	return sb.join('\n') + '\n'
}

fn fun_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id6: [cast \$r.id6 :int], k2: [cast \$r.k2 :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fun_eval(prog string, walker bool) string {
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

const fun_g8_inner = '[?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]]'

const fun_taken = [
	// H2O g1q8 as written: the grouping in place, the largest two of a float by an int key
	'[?to-array [?for [in \$g ${fun_g8_inner}] [in \$v \$g.top] [yield {id6: \$g.id6, largest_v3: \$v}]]]',
	// the grouping bound to a name first
	'[?let [= \$a ${fun_g8_inner}] [?to-array [?for [in \$g \$a] [in \$v \$g.top] [yield {id6: \$g.id6, largest_v3: \$v}]]]]',
	// an int list, several plain fields of the group, the item first and twice
	'[?to-array [?for [in \$g [?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.k2] [yield {k2: \$key, n: \$count, lo: [?for-array [in \$v \$group/v1] [order-by \$v] [take 3] [yield \$v]]}]]]] [in \$x \$g.lo] [yield {x: \$x, k2: \$g.k2, n: \$g.n, x2: \$x}]]]',
	// every list empty: no record
	'[?to-array [?for [in \$g [?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.k2] [yield {k2: \$key, none: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 0] [yield \$v]]}]]]] [in \$v \$g.none] [yield {k2: \$g.k2, v: \$v}]]]',
]

// not the shape: the walker (or another pass) answers, the same as before
const fun_left = [
	// a [where] after the second generator
	'[?to-array [?for [in \$g ${fun_g8_inner}] [in \$v \$g.top] [where [> \$v 50.0]] [yield {id6: \$g.id6, largest_v3: \$v}]]]',
	// the group record itself yielded
	'[?to-array [?for [in \$g ${fun_g8_inner}] [in \$v \$g.top] [yield {g: \$g.id6, w: [+ \$v 1.0]}]]]',
	// a scalar yield
	'[?to-array [?for [in \$g ${fun_g8_inner}] [in \$v \$g.top] [yield \$v]]]',
]

fn test_an_unnest_of_a_shaped_lists_list_field_answers_its_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-unnest-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_unnest_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// 40,000 groups of two items: 80,000 records, past one chunk of the answer
	path := os.join_path(dir, 'g.csv')
	os.write_file(path, fun_csv(200000, 40000)) or { panic(err) }
	for q in fun_taken {
		prog := fun_program(path, q)
		g_fused_workers = 0
		walk := fun_eval(prog, true)
		assert !walk.starts_with('ERR '), walk.limit(200)
		for workers in [1, 3] {
			g_fused_workers = workers
			g_fa_unnest_off = false
			before := g_fa_unnest_runs
			fused := fun_eval(prog, false)
			assert fused == walk, '${q.limit(70)} on ${workers} workers: the unnest differs from the walker'
			assert g_fa_unnest_runs == before + 1, '${q.limit(70)} on ${workers} workers: the unnest did not answer it'
			g_fa_unnest_off = true
			before_off := g_fa_unnest_runs
			off := fun_eval(prog, false)
			assert off == walk, '${q.limit(70)} on ${workers} workers: the switch off differs from the walker'
			assert g_fa_unnest_runs == before_off, '${q.limit(70)} on ${workers} workers: the switch did not turn the unnest off'
			g_fa_unnest_off = false
		}
	}
	for q in fun_left {
		prog := fun_program(path, q)
		g_fused_workers = 0
		walk := fun_eval(prog, true)
		assert !walk.starts_with('ERR '), walk.limit(200)
		g_fused_workers = 1
		before := g_fa_unnest_runs
		fused := fun_eval(prog, false)
		assert fused == walk, '${q.limit(70)}: differs from the walker'
		assert g_fa_unnest_runs == before, '${q.limit(70)}: the unnest took a comprehension not of its shape'
	}
}
