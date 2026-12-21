module main

import os
import testenv

// group_by_memory_test.v — cx-private#1869 (cx-examples#291/#292): a
// [?for] that reaches a [group-by] buffered every frame its prefix produced
// before partitioning them — a MatchEnv over a chain of child frames, one
// per generator and [= …] binding, about 2.7 KB a row. cx-examples'
// csv-aggregate (2,000,000 rows, two bindings, grouped by two columns)
// held 13 GB; at 200,000 rows the collector marked 1,011 MB against the
// parsed rows' 184 MB. An INERT key (bindings with plain steps, literals)
// now partitions the frames as the prefix produces them
// (for_group_by_streamed): a group keeps its first frame and its members'
// binder values, and every other frame is garbage once its key is read.
//
// And when the rest reads $group only as columns ($group/NAME…), the group
// is bound as those columns — the values, frame order — instead of one
// [item [NAME …] …] element per member (for_rest_group_columns).
//
// The reading is the collector's own: the largest `marked=` VGC_GCTRACE
// prints for the child, the live set at a collection, so the bound does not
// move with the box's load. Measured on box-2 2026-10-10 (V fork 66580d4028),
// 100,000 rows of {k, v}, two bindings, grouped by $r.k (the rows alone mark
// 17 MB): with [\$sum \$group/b] 504 MB marked buffered, 83 MB streamed,
// 30 MB columnar; with [\$count \$group] (members built) 504 and 83 MB. The
// bounds, 60 MB and 200 MB, are 2x and 2.4x the fix and 8x and 2.5x under
// the buffered path.

const group_rows = 100_000

const group_columns_budget_mb = 60

const group_members_budget_mb = 200

fn group_prog(yield_expr string) string {
	return '[?let [= \$rows [?for [in \$i [\$range 1 ${group_rows}]] [yield {k: [\$string [% \$i 4]], v: \$i}]]] ' +
		'[\$sum [?for [in \$r \$rows] [= \$a [* \$r.v 2]] [= \$b [+ \$a 1]] [group-by \$r.k] [yield ${yield_expr}]]]]'
}

// run_grouped runs prog in a child with VGC_GCTRACE and answers its printed
// value and the largest live set a collection marked.
fn run_grouped(prog string) (string, int) {
	cx := testenv.cx_bin()
	res := os.execute('VGC_GCTRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)} 2>&1')
	assert res.exit_code == 0, 'cx -e failed: ${res.output.limit(2000)}'
	answer := res.output.split_into_lines().filter(!it.starts_with('[gc ') && !it.starts_with('[gate ')).join('').trim_space()
	marked := max_marked_mb(res.output)
	// -1: no `[gc …]` line at all. 0 is a reading: a live set under 1 MB at
	// every collection (cx-core-code#313's folded columns over a lazy range)
	assert marked >= 0, 'VGC_GCTRACE printed no collection (cx ${cx}): ${res.output.limit(2000)}'
	return answer, marked
}

fn max_marked_mb(out string) int {
	mut m := -1
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		if m < 0 {
			m = 0
		}
		for f in line.split(' ') {
			if f.starts_with('marked=') {
				v := f.all_after('marked=').all_before('MB').int()
				if v > m {
					m = v
				}
			}
		}
	}
	return m
}

fn test_group_by_with_bindings_does_not_buffer_its_frames() {
	answer, marked := run_grouped(group_prog('[\$count \$group]'))
	assert answer == '${group_rows}', 'wrong grouped count: ${answer}'
	assert marked < group_members_budget_mb, 'a [group-by] over ${group_rows} rows with two bindings marked ${marked} MB live (budget ${group_members_budget_mb} MB): the prefix buffered its frames again'
}

fn test_a_group_read_by_columns_holds_only_its_columns() {
	answer, marked := run_grouped(group_prog('[\$sum \$group/b]'))
	assert answer == '10000200000', 'wrong grouped sum: ${answer}'
	assert marked < group_columns_budget_mb, 'a [group-by] over ${group_rows} rows read as \$group/b marked ${marked} MB live (budget ${group_columns_budget_mb} MB): the group was built as members, or the frames buffered'
}

// A column the rest reads only as [$sum $group/NAME] folds into its partial
// sum every group_sum_chunk values (group_sum_partial): the group holds its
// sums, not its rows. 1,000,000 rows from a range, four summed columns,
// grouped four ways, measured on box-2 2026-10-10 (V fork 75efae048c): 142 MB
// marked unfolded, 23 MB folded (the range's own 1,000,000 values). The
// bound, 50 MB, is 2.2x the fix and 2.8x under the unfolded columns.
const summed_rows = 1_000_000

const summed_budget_mb = 50

fn test_a_summed_only_column_folds_as_its_rows_arrive() {
	prog := '[\$sum [?for [in \$i [\$range 1 ${summed_rows}]] [= \$a [+ \$i 1]] [= \$b [* \$i 2]] [= \$c [- \$i 1]] [= \$d [* \$i 3]] [= \$k [% \$i 4]] [group-by \$k] ' +
		'[yield [+ [\$sum \$group/a] [\$sum \$group/b] [\$sum \$group/c] [\$sum \$group/d]]]]]'
	answer, marked := run_grouped(prog)
	assert answer == '3500003500000', 'wrong folded sum: ${answer}'
	assert marked < summed_budget_mb, 'a [group-by] over ${summed_rows} rows with four columns read as [\$sum \$group/NAME] marked ${marked} MB live (budget ${summed_budget_mb} MB): the summed columns kept their rows'
}
