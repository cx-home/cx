module code

import os

// fused_group_fold_test.v — cx-platform-store#93 (q4: SQL's join + GROUP BY through the store's
// Postgres listener). The facade writes
//
//   SELECT c.city, count(*), sum(o.total) FROM orders o JOIN customers c ON c.id = o.customer_id
//   GROUP BY c.city
//
// as the grouped comprehension
//
//   [?for [in $t-o $orders] [join $customers on [= $t-c.id $t-o.customer_id] as=t-c]
//         [= $sql-1 $t-c.city] [= $sql-2 $t-o.total] [group-by $t-c.city]
//         [yield [row city=[$coalesce [$first $group/sql-1] null] n=[$coalesce $count null]
//                     revenue=[$coalesce [$sum $group/sql-2] null]]]]
//
// which the grouped pass (fused_list.v) took, copying every row's city node and total into its
// group's columns each statement (1 M rows: the daemon's heap grew to 4 GB over a 5 s loop). A
// column read only by [$first $group/X] now keeps its group's first value alone, and a summed-only
// plain int field folds in the scan into one checked accumulator a group (its prefixes tracked, so
// an overflow anywhere declines to the unfolded pass and the walker's refusal): no value of either
// is held per row. g_fl_gfold_runs counts the passes that folded, g_fl_gfold_held the values the
// scan's groups held for the last one, g_fl_gfold_declined the passes an overflow sent back to
// the unfolded columns. The join's presence and the key's probes are written in the workers' own
// arrays (fl_join_vec_scr, g_fl_join_scr). Every arm answers the walker's bytes on 1 and 3 workers.

const fgf_orders = 200000

fn fgf_eval(prog string, walker bool) string {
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

// fgf_files writes the orders (`total` by `tot(i)`; '' an empty cell) and 3,000 customers (50
// cities; customer 1 alone in city `solo`, which order 777 alone names; customer 7's city empty
// when `null_city`); an order of every 97 names customer 4000, which no customer is.
fn fgf_files(dir string, tag string, tot fn (int) string, null_city bool) (string, string) {
	mut o := []string{cap: fgf_orders + 1}
	o << 'id,customer_id,total'
	for i in 1 .. fgf_orders + 1 {
		cust := if i == 777 {
			1
		} else if i % 97 == 0 {
			4000
		} else {
			2 + (i * 7) % 2999
		}
		o << '${i},${cust},${tot(i)}'
	}
	mut c := ['id,name,city']
	for k in 1 .. 3001 {
		city := if k == 1 {
			'solo'
		} else if null_city && k == 7 {
			''
		} else {
			'city${k % 50}'
		}
		c << '${k},c${k},${city}'
	}
	po := os.join_path(dir, 'orders-${tag}.csv')
	pc := os.join_path(dir, 'customers-${tag}.csv')
	os.write_file(po, o.join('\n') + '\n') or { panic(err) }
	os.write_file(pc, c.join('\n') + '\n') or { panic(err) }
	return po, pc
}

fn fgf_prog(po string, pc string, total string, city string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$xo [\$csv:rows [\$io:open '${po}' \"r\"]]] [= \$xc [\$csv:rows [\$io:open '${pc}' \"r\"]]]\n" +
		'  [= \$orders [?for [in \$r \$xo] [yield {id: [cast \$r.id :int], customer_id: [cast \$r.customer_id :int], total: ${total}}]]]\n' +
		'  [= \$customers [?for [in \$r \$xc] [yield {id: [cast \$r.id :int], name: \$r.name, city: ${city}}]]]\n' +
		'  ${q}]\n'
}

const fgf_q4 = '[?for [in \$t-o \$orders] [join \$customers on [= \$t-c.id \$t-o.customer_id] as=t-c] [= \$sql-1 \$t-c.city] [= \$sql-2 \$t-o.total] [group-by \$t-c.city] [yield [row city=[\$coalesce [\$first \$group/sql-1] null] n=[\$coalesce \$count null] revenue=[\$coalesce [\$sum \$group/sql-2] null]]]]'

// the key and another joined field's first value, the count and the sum
const fgf_q4_name = '[?for [in \$t-o \$orders] [join \$customers on [= \$t-c.id \$t-o.customer_id] as=t-c] [= \$sql-1 \$t-c.city] [= \$sql-2 \$t-o.total] [= \$sql-3 \$t-c.name] [group-by \$t-c.city] [yield [row city=[\$coalesce [\$first \$group/sql-1] null] who=[\$coalesce [\$first \$group/sql-3] null] n=[\$coalesce \$count null] revenue=[\$coalesce [\$sum \$group/sql-2] null]]]]'

// a [$max] beside the [$sum] of the same column: it is not summed-only, so it is not folded
const fgf_q4_max = '[?for [in \$t-o \$orders] [join \$customers on [= \$t-c.id \$t-o.customer_id] as=t-c] [= \$sql-1 \$t-c.city] [= \$sql-2 \$t-o.total] [group-by \$t-c.city] [yield [row city=[\$coalesce [\$first \$group/sql-1] null] revenue=[\$coalesce [\$sum \$group/sql-2] null] top=[\$coalesce [\$max \$group/sql-2] null]]]]'

// a join that matches no order: no group
const fgf_q4_none = '[?for [in \$t-o \$orders] [join \$customers on [= \$t-c.id [+ \$t-o.customer_id 100000]] as=t-c] [= \$sql-1 \$t-c.city] [= \$sql-2 \$t-o.total] [group-by \$t-c.city] [yield [row city=[\$coalesce [\$first \$group/sql-1] null] n=[\$coalesce \$count null] revenue=[\$coalesce [\$sum \$group/sql-2] null]]]]'

struct FgfCase {
	name  string
	tag   string
	tot   fn (int) string = unsafe { nil }
	total string
	city  string
	q     string
	ncity bool
	fold  bool // the pass folds (g_fl_gfold_runs) and holds at most a first value a group a range
	decl  bool // an overflow sends the pass back to the unfolded columns
}

fn test_the_q4_grouping_folds_its_aggregates_in_the_scan_as_the_walker_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-fold-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	int_tot := fn (i int) string {
		return '${(1 + i % 5) * (100 + (13 * i) % 900)}'
	}
	cast_int := '[cast \$r.total :int]'
	cast_city := '\$r.city'
	cases := [
		FgfCase{
			name:  'q4'
			tag:   'int'
			tot:   int_tot
			total: cast_int
			city:  cast_city
			q:     fgf_q4
			fold:  true
		},
		FgfCase{
			name:  'q4 with a second first'
			tag:   'int'
			tot:   int_tot
			total: cast_int
			city:  cast_city
			q:     fgf_q4_name
			fold:  true
		},
		FgfCase{
			name:  'q4 with a max of the summed column'
			tag:   'int'
			tot:   int_tot
			total: cast_int
			city:  cast_city
			q:     fgf_q4_max
		},
		FgfCase{
			name:  'no row joins'
			tag:   'int'
			tot:   int_tot
			total: cast_int
			city:  cast_city
			q:     fgf_q4_none
		},
		FgfCase{
			name:  'float sums'
			tag:   'flt'
			tot:   fn (i int) string {
				return '${i % 1000}.${(i * 7919) % 1000:03}'
			}
			total: '[cast \$r.total :float]'
			city:  cast_city
			q:     fgf_q4
		},
		FgfCase{
			name:  'null sum operands'
			tag:   'nul'
			tot:   fn (i int) string {
				return if i % 11 == 0 { '' } else { '${i % 1000}' }
			}
			total: '[?if [= \$r.total ""] [then null] [else [cast \$r.total :int]]]'
			city:  cast_city
			q:     fgf_q4
		},
		FgfCase{
			name:  'an int sum that overflows'
			tag:   'big'
			tot:   fn (i int) string {
				return if i % 1000 == 3 { '4000000000000000000' } else { '${i % 1000}' }
			}
			total: cast_int
			city:  cast_city
			q:     fgf_q4
			decl:  true
		},
		FgfCase{
			name:  'an int sum whose prefixes stay inside the i64'
			tag:   'alt'
			tot:   fn (i int) string {
				return if i % 2 == 0 { '400000000000000' } else { '-400000000000000' }
			}
			total: cast_int
			city:  cast_city
			q:     fgf_q4
			fold:  true
		},
		FgfCase{
			name:  'a key with nulls'
			tag:   'ncity'
			tot:   int_tot
			total: cast_int
			city:  '[?if [= \$r.city ""] [then null] [else \$r.city]]'
			q:     fgf_q4
			ncity: true
		},
	]
	for c in cases {
		po, pc := fgf_files(dir, c.tag, c.tot, c.ncity)
		prog := fgf_prog(po, pc, c.total, c.city, c.q)
		g_fused_workers = 0
		walk := fgf_eval(prog, true)
		if c.decl {
			assert walk.contains('CXER3000') || walk.contains('overflow'), '${c.name}: ${walk.limit(300)}'
		} else {
			assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(300)}'
		}
		if c.name == 'q4' {
			// the one-row group and the dropped orders are in the answer as the walker has them
			assert walk.contains('city=solo n=1 '), walk.limit(400)
		}
		for workers in [1, 3] {
			g_fused_workers = workers
			r0 := g_fl_gfold_runs
			d0 := g_fl_gfold_declined
			k0 := g_fl_gfold_key_reuse
			j0 := g_fl_join_scr
			fused := fgf_eval(prog, false)
			assert fused == walk, '${c.name} on ${workers} workers: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
			if c.fold {
				assert g_fl_gfold_runs == r0 + 1, '${c.name} on ${workers} workers: the pass did not fold'
				assert g_fl_gfold_declined == d0, '${c.name} on ${workers} workers: the fold declined'
				// the city: at most its first value a group a range (51 groups); the sum: nothing
				firsts := if c.q == fgf_q4_name { 2 } else { 1 }
				assert g_fl_gfold_held <= u64(51 * workers * firsts), '${c.name} on ${workers} workers: the groups held ${g_fl_gfold_held} values'
				// the first city of a group is read off the key's own vector
				assert g_fl_gfold_key_reuse > k0, '${c.name} on ${workers} workers: the key was read twice'
				// the key's and the join's probes are written in the workers' own arrays
				assert g_fl_join_scr > j0, '${c.name} on ${workers} workers: the join probes took fresh arrays'
			}
			if c.decl {
				assert g_fl_gfold_declined > d0, '${c.name} on ${workers} workers: the overflow did not decline the fold'
			}
		}
	}
}

// the switches off (g_fl_gfold_off, g_fl_join_scr_off): the unfolded columns and fresh probe
// arrays, the same answer
fn test_the_group_fold_switched_off_answers_the_same() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-group-fold-off-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fl_gfold_off = false
		g_fl_join_scr_off = false
	}
	caps_set_all()
	effects_trace_disable()
	po, pc := fgf_files(dir, 'off', fn (i int) string {
		return '${i % 1000}'
	}, false)
	prog := fgf_prog(po, pc, '[cast \$r.total :int]', '\$r.city', fgf_q4)
	on := fgf_eval(prog, false)
	g_fl_gfold_off = true
	g_fl_join_scr_off = true
	r0 := g_fl_gfold_runs
	j0 := g_fl_join_scr
	off := fgf_eval(prog, false)
	assert g_fl_gfold_runs == r0, 'the fold ran with its switch off'
	assert g_fl_join_scr == j0, 'the join probes took the scratch with its switch off'
	assert on == off, '${on.limit(200)} / ${off.limit(200)}'
}
