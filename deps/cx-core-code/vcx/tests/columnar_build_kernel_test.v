module main

import os
import testenv

// columnar_build_kernel_test.v — `cx build --native` emits a column kernel
// (cx-core-code#169, columnar.md §5.7): the training run of a program whose
// group-by over a shaped record list folds int columns generates the fused
// pass's kernel (fused_kernel.v: the counts and every int sum or mean in one
// loop per chunk), the executable links it under its key and runs it (its
// trace says `kernel fa-isum … linked`), and the answer is cx's exactly —
// with the kernel's overflow bail leaving the comprehension to the walker as
// the V loop does. Before the kernel, `cx build --native` linked 0 native
// functions for these programs (measure/native-epic-2-53, H2O group-by).

const kernel_rows = 150000 // three chunks of a shaped record list (chunk_rows_max 65,536)

fn kernel_program(by string, yield string) string {
	return "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/math' as=math] [?lib 'cx-stdlib/json' as=json]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id4: [cast \$r.id4 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :int], v4: [cast \$r.v4 :float]}]]]
      [= \$ans [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [= \$v4 \$r.v4] [group-by \$r.${by}] [yield ${yield}]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] \"err\"]] [\$env:exit 0]]]"
}

fn kernel_csv(path string, big bool, many bool) {
	kernel_csv_r(path, big, many, false)
}

// kernel_csv_r is kernel_csv with `row`: a text key a row (150,000 values), which leaves its
// dictionary and is plain utf8 in every chunk (cx-core-code#270 slices 1 + 2)
fn kernel_csv_r(path string, big bool, many bool, row bool) {
	mut b := []string{cap: kernel_rows + 1}
	b << 'id1,id4,v1,v2,v3,v4'
	for i in 0 .. kernel_rows {
		v3 := if big { '4611686018427387904' } else { '${i64(i) * 7919 + 10000000000}' }
		// many: 30,000 text keys, so the first chunk opens more than fa_part_min_groups groups and
		// the pass is the partitioned one over the intern's partitions (fused_agg_part.v)
		id1 := if row {
			'r${i:06}'
		} else if many {
			'k${(i * 7) % 30000:05}'
		} else {
			'id${i % 10:03}'
		}
		b << '${id1},${i % 7 + 1},${i % 5 + 1},${(i * 31) % 101},${v3},${(i * 17) % 89}.25'
	}
	os.write_file(path, b.join('\n') + '\n') or { panic(err) }
}

fn kit_ok() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn build_and_compare(name string, prog_src string, big bool, want_kernel bool) {
	build_and_compare_k(name, prog_src, big, false, if want_kernel { 'fa-isum' } else { '' })
}

fn build_and_compare_k(name string, prog_src string, big bool, many bool, want string) {
	build_and_compare_kr(name, prog_src, big, many, false, want)
}

fn build_and_compare_kr(name string, prog_src string, big bool, many bool, row bool, want string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-k169-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	csv := os.join_path(dir, '${name}.csv')
	out := os.join_path(dir, name)
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, prog_src) or { panic(err) }
	kernel_csv_r(csv, big, many, row)
	b := os.execute('${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(csv)}')
	assert b.exit_code == 0, '${name}: cx build --native failed: ${b.output}'
	n := b.output.all_before(' native function(s) linked').all_after_last(' ').int()
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(csv)}')
	assert direct.exit_code == 0, '${name}: cx interpreted failed: ${direct.output}'
	trace_f := os.join_path(home, 'trace')
	built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= CX_NATIVE_TRACE=1 CX_FA_DEBUG=1 ${os.quoted_path(out)} ${os.quoted_path(csv)} 2>${os.quoted_path(trace_f)}')
	trace := os.read_file(trace_f) or { '' }
	assert built.exit_code == 0, '${name}: the built executable failed: ${built.output} ${trace}'
	assert built.output == direct.output, '${name}: built ${built.output} vs cx interpreted ${direct.output}'
	if want == 'run-route' {
		assert trace.contains('takes the run route (native kernel true)'), '${name}: OUT did not take the run route: ${trace}'
	} else if want == 'code' {
		// a key that keeps its dictionary folds by the dictionary index (cx-core-code#270)
		assert trace.contains('takes a code ('), '${name}: OUT did not fold by a code: ${trace}'
		assert !trace.contains('takes the run route'), '${name}: OUT took the run route over a dictionary key: ${trace}'
	} else if want != '' {
		assert n >= 1, '${name}: cx build --native linked ${n} native functions: ${b.output}'
		assert trace.contains('kernel ${want}') && trace.contains(' linked'), '${name}: no linked ${want} kernel ran: ${trace}'
		assert !trace.contains('not linked'), '${name}: a chunk shape had no linked kernel: ${trace}'
	}
	assert !os.exists(os.join_path(home, '.cache', 'cx-native')), '${name}: OUT wrote the native cache'
}

fn test_cx_build_native_links_the_group_by_int_fold_kernel_text_key() {
	if !kit_ok() {
		return
	}
	build_and_compare('textkey', kernel_program('id1', '{id1: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3], m1: [\$math:mean \$group/v1]}'), false,
		true)
}

fn test_cx_build_native_links_the_group_by_int_fold_kernel_int_key() {
	if !kit_ok() {
		return
	}
	build_and_compare('intkey', kernel_program('id4', '{id4: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}'), false, true)
}

fn test_the_kernels_overflow_bail_leaves_the_walkers_answer() {
	if !kit_ok() {
		return
	}
	// every v3 is 2^62: the int fold overflows in the first group, the kernel bails, the
	// comprehension goes to the walker, and OUT answers what cx answers
	build_and_compare('overflow', kernel_program('id1', '{id1: \$key, v3: [\$sum \$group/v3]}'), true, false)
}

// a one-part text key with many groups that keeps its dictionary (30,000 keys x 5 rows): the load
// keeps the column a dictionary and OUT folds by the dictionary index ('takes a code'), the route
// cx-core-code#270 slices 1 + 2 put where the run route was; the answer is cx's exactly
fn test_cx_build_native_folds_a_dictionary_text_key_of_many_groups_by_its_code() {
	if !kit_ok() {
		return
	}
	build_and_compare_k('partkey', kernel_program('id1', '{id1: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3], m1: [\$math:mean \$group/v1]}'), false, true, 'code')
}

// a one-part text key a row (150,000 values, plain in every chunk): OUT takes the run route
// (fa_intern_runs, one walk per partition that codes and folds its groups), as the interpreted path
// does — measure/native-epic-2-74 read it even or better than the second kernel (fk_part_run over the
// intern's partitions) on all ten H2O group-by queries (cx-core-code#169); the answer is cx's exactly
fn test_cx_build_native_takes_the_run_route_for_a_text_key_of_many_groups() {
	if !kit_ok() {
		return
	}
	build_and_compare_kr('rowkey', kernel_program('id1', '{id1: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3], m1: [\$math:mean \$group/v1]}'), false, false, true, 'run-route')
}

fn test_the_partitioned_kernels_overflow_bail_leaves_the_walkers_answer() {
	if !kit_ok() {
		return
	}
	// every v3 is 2^62: a group of five rows overflows, the kernel bails, the walker answers
	build_and_compare_k('partover', kernel_program('id1', '{id1: \$key, v3: [\$sum \$group/v3]}'), true, true, '')
}

// a one-part dictionary text key with many groups and outputs the walk folds in row order (a float
// mean, an int max and min): OUT folds by the dictionary index too (cx-core-code#270)
fn test_cx_build_native_folds_a_dictionary_text_key_s_laid_out_outputs_by_its_code() {
	if !kit_ok() {
		return
	}
	build_and_compare_k('partlay', kernel_program('id1', '{id1: \$key, v1: [\$sum \$group/v1], m4: [\$math:mean \$group/v4], r12: [- [\$max \$group/v1] [\$min \$group/v2]]}'), false, true, 'code')
}

// a one-part text key a row with outputs the walk folds in row order: OUT takes the run route too,
// where the third kernel (fk_lay_run) laid them out
fn test_cx_build_native_takes_the_run_route_for_a_text_key_s_laid_out_outputs() {
	if !kit_ok() {
		return
	}
	build_and_compare_kr('rowlay', kernel_program('id1', '{id1: \$key, v1: [\$sum \$group/v1], m4: [\$math:mean \$group/v4], r12: [- [\$max \$group/v1] [\$min \$group/v2]]}'), false, false, true, 'run-route')
}

// TPC-H q1's shape (cx-core-code#169 on #163's grouped pass): a [where] on a date text field before
// the [group-by], a product binding of decimals, a tuple key, and a yield of the count and the sums.
// The grouped pass (fused_list.v) groups the kept rows; in OUT the summed-only
// decimal columns fold in one C loop per chunk (kernel fl-gsum: each kept row's group, every summed column's
// checked i64 fold on its mantissa, one partial per touched group per chunk), where the V loop
// appended every kept row's value to its group's column. The answer is cx's exactly.
fn q1_program(key string) string {
	return q1_program_x(key, '', '')
}

// q1_program_x is q1_program with `binds` after its bindings and `ys` after its yield's fields.
fn q1_program_x(key string, binds string, ys string) string {
	return "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/json' as=json]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], f: \$r.f, t: \$r.t, s: \$r.s, q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], d: [cast \$r.d :decimal]}]]]
      [= \$ans [?for [in \$l \$d] [where [<= \$l.s \"1998-09-02\"]] [= \$qty \$l.q] [= \$price \$l.p] [= \$dp [* \$l.p [- 1 \$l.d]]] [= \$disc \$l.d]${binds} [group-by (\$l.f, \$l.${key})] [order-by \$key] [yield {f: [\$nth \$key 1], k2: [\$nth \$key 2], n: \$count, qty: [\$sum \$group/qty], price: [\$sum \$group/price], dp: [\$sum \$group/dp], disc: [\$sum \$group/disc]${ys}}]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] [\$string \$ans] \"err\"]] [\$env:exit 0]]]"
}

fn q1_csv(path string, big bool) {
	mut b := []string{cap: kernel_rows + 1}
	b << 'g,f,t,s,q,p,d'
	flags := ['A', 'N', 'R']
	for i in 0 .. kernel_rows {
		cents := i64(i) * 7919 % 10000000 + 90000
		q := if big { '92233720368547758.07' } else { '${i % 50 + 1}.00' }
		b << '${i % 7 + 1},${flags[i % 3]},${if i % 4 == 0 { 'O' } else { 'F' }},199${i % 9}-0${i % 9 + 1}-1${i % 9},${q},${cents / 100}.${cents % 100:02},0.0${i % 10}'
	}
	os.write_file(path, b.join('\n') + '\n') or { panic(err) }
}

fn q1_build_and_compare(name string, key string, big bool, kernels []string) {
	q1_build_and_compare_p(name, q1_program(key), big, kernels)
}

fn q1_build_and_compare_p(name string, src string, big bool, kernels []string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-k169-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	csv := os.join_path(dir, '${name}.csv')
	out := os.join_path(dir, name)
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, src) or { panic(err) }
	q1_csv(csv, big)
	b := os.execute('${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(csv)}')
	assert b.exit_code == 0, '${name}: cx build --native failed: ${b.output}'
	n := b.output.all_before(' native function(s) linked').all_after_last(' ').int()
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(csv)}')
	assert direct.exit_code == 0, '${name}: cx interpreted failed: ${direct.output}'
	assert !direct.output.starts_with('err'), '${name}: the program answers no json: ${direct.output}'
	trace_f := os.join_path(home, 'trace')
	built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= CX_NATIVE_TRACE=1 ${os.quoted_path(out)} ${os.quoted_path(csv)} 2>${os.quoted_path(trace_f)}')
	trace := os.read_file(trace_f) or { '' }
	assert built.exit_code == 0, '${name}: the built executable failed: ${built.output} ${trace}'
	assert built.output == direct.output, '${name}: built ${built.output} vs cx interpreted ${direct.output}'
	if kernels.len > 0 {
		assert n >= 1, '${name}: cx build --native linked ${n} native functions: ${b.output}'
		for k in kernels {
			assert trace.contains('kernel ${k}') && trace.contains(' linked'), '${name}: no linked ${k} kernel ran: ${trace}'
		}
		assert !trace.contains('not linked'), '${name}: a chunk shape had no linked kernel: ${trace}'
	}
	assert !os.exists(os.join_path(home, '.cache', 'cx-native')), '${name}: OUT wrote the native cache'
}

fn test_cx_build_native_links_the_grouped_pass_sum_kernel_for_a_q1_shaped_grouping() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare('q1', 'g', false, ['fl-gsum'])
}

fn test_the_grouped_pass_sum_kernels_overflow_bail_leaves_the_v_loops_answer() {
	if !kit_ok() {
		return
	}
	// every q is 92233720368547758.07 (a mantissa of 2^63 - 1 at scale 2): a group's fold passes
	// the i64 in the kernel, which bails; the chunk takes the V loop (every kept row's value
	// appended), $sum folds them on the exact lane, and OUT answers what cx answers
	q1_build_and_compare('q1over', 'g', true, [])
}

// the grouped pass's key (cx-core-code#169): every part of q1's key a dictionary text column, so in
// OUT one C loop per chunk finds each kept row's group from its parts' dictionary codes (kernel
// fl-gkey: the codes' mixed index into the chunk's group map, the group's count), where the V loop
// imaged the key and looked it up per row; a code the map has not seen yet returns to V, which
// finds or opens its group by the image and resumes the loop. The answer is cx's exactly.
fn test_cx_build_native_links_the_grouped_pass_key_kernel_for_a_q1_shaped_grouping() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare('q1key', 't', false, ['fl-gkey', 'fl-gsum'])
}

// the grouped pass's product bindings (cx-core-code#169 on #163's :mul kernel): q1's
// [* $l.p [- 1 $l.d]] folds in one C loop per chunk (kernel fl-arith: the whole expression per row,
// each step checked on the i64 fixed point as fl_arith_num folds it), where V made a column per
// step; a step past the i64 or past scale 18 leaves the chunk to V, which answers as before.
fn test_cx_build_native_links_the_grouped_pass_arithmetic_kernel_for_a_q1_shaped_grouping() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare('q1arith', 't', false, ['fl-arith', 'fl-gkey', 'fl-gsum'])
}

// the arithmetic kernel reads its decimal128 and int leaves in place (cx-core-code#169): q1's
// [* $l.p [- 1 $l.d]] reads p's and d's cells from the chunk's columns in the C loop
// (kernel fl-arith-col), where each leaf was first copied to a column of i64 (fl_vec); a cell past
// the i64 leaves the chunk to fl_arith_num, which answers as before.
fn test_cx_build_native_s_arithmetic_kernel_reads_its_columns_in_place_for_a_q1_shaped_grouping() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare('q1leaf', 't', false, ['fl-arith-col', 'fl-gkey', 'fl-gsum'])
}

// the grouped pass's sum kernel reads its decimal128 columns in place (cx-core-code#169): q1's
// summed fields (quantity, price, discount) are read from the chunk's cells in the C loop (kernel
// fl-gsum-col), where each was first copied to a column of i64 mantissas (fl_vec); a cell past the
// i64 leaves the chunk to the V loop, which copies the column as before (and the walker answers).
fn test_cx_build_native_s_sum_kernel_reads_its_decimal_columns_in_place_for_a_q1_shaped_grouping() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare('q1gcol', 't', false, ['fl-gsum-col', 'fl-gkey', 'fl-arith-col'])
}

// a bound literal is one value a row in the grouped pass's kernels too (cx-core-code#245 in OUT): q1
// with [= $one 1] and [= $half 0.5] summed beside its fields — the decimal literal's column is folded
// by fl-gsum (a decimal binding, not a field, so not read in place), the int one by the V loop; both
// answer cx's (n, 0.5 n per group), never field 0's column.
fn test_cx_build_native_s_grouped_kernels_sum_a_bound_literal_as_one_value_a_row() {
	if !kit_ok() {
		return
	}
	src := q1_program_x('t', ' [= \$one 1] [= \$half 0.5]', ', one: [\$sum \$group/one], half: [\$sum \$group/half]')
	q1_build_and_compare_p('q1lit', src, false, ['fl-gsum-col', 'fl-gkey', 'fl-gsum'])
}

// cx-core-code#258: a grouped pass with a two-operand [where] (lever 9 lets a field-to-field
// comparison into the pass; fl_cmp_vecs) answers only the rows the comparison keeps, in OUT as in
// cx. Red: with every key part a dictionary text column the key kernel (fl-gkey) counted every row
// the selection kernels kept and skipped the comparison; with an int key the V loop skipped a row
// the comparison drops but the sum kernel (fl-gsum) still folded it, under the group a stale entry
// of its row-to-group map named. The comparison is text to text: f (A/N/R) < t (O/F) keeps A·F,
// A·O and N·O.
const q258_where = ' [where [< \$l.f \$l.t]]'

fn test_cx_build_native_s_key_kernel_keeps_only_the_rows_a_two_operand_where_keeps() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare_p('q1keycmp', q1_program_x('t', q258_where, ''), false, [
		'fl-gkey',
	])
}

fn test_cx_build_native_s_sum_kernel_folds_only_the_rows_a_two_operand_where_keeps() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare_p('q1sumcmp', q1_program_x('g', q258_where, ''), false, [
		'fl-gsum',
	])
}

// cx-core-code#257: a grouped pass keyed by a text lookup ([group-by [$map:get $m $l.k]] — TPC-H q5's
// nation name, q7's nation pair, q21's supplier name) builds, and OUT answers what cx answers. The
// lookup's key vector is text with a dictionary of nodes (each row's value index in lids) but no
// column; the key kernel (fl-gkey) took every text key with a dictionary as a dictionary column and
// read the width of its nil column on a worker thread: the training run of `cx build --native`
// (CX_NATIVE=sync CX_NATIVE_EMIT) ended with SIGSEGV (exit 139). Red at 0b7b3153.
fn q257_program(key string) string {
	return "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/json' as=json] [?lib 'cx-stdlib/map' as=map]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {g: [cast \$r.g :int], f: \$r.f, t: \$r.t, s: \$r.s, q: [cast \$r.q :decimal], p: [cast \$r.p :decimal], d: [cast \$r.d :decimal]}]]]
      [= \$names [?for-map [in \$r \$d] [group-by \$r.g] [yield-map \$key [?str \"group-{\$key}\"]]]]
      [= \$ans [?to-array [?for [in \$l \$d] [where [<= \$l.s \"1998-09-02\"]] [where [\$present [\$map:get \$names \$l.g]]] [= \$dp [* \$l.p [- 1 \$l.d]]] [group-by ${key}] [= \$rev [\$sum \$group/dp]] [order-by \$rev desc] [yield {k: \$key, n: \$count, rev: \$rev}]]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] [\$string \$ans] \"err\"]] [\$env:exit 0]]]"
}

fn test_cx_build_native_builds_a_grouped_pass_keyed_by_a_text_lookup() {
	if !kit_ok() {
		return
	}
	q1_build_and_compare_p('q257look', q257_program('[\$map:get \$names \$l.g]'), false, [])
}

// https://github.com/cx-home/cx-core-code/issues/339 S5b (a), H2O g5: a build trained at several
// workers answers an int key of many groups (30,000 values over 150,000 rows; the first chunk opens
// more than fa_part_min_groups) by the packed route, which calls no fa-isum; OUT run at one worker
// scans it (fa_scan) and asks for the fa-isum unit of each chunk's shape. The training run
// generates those units whatever route it takes (g_fk_isum_trained), so OUT at one worker links
// them ('kernel fa-isum … linked', never 'not linked') and answers cx's answer; with
// CX_FA_ISUM_TRAIN=0 in the build, OUT at one worker reads 'not linked' (the control).
fn manykey_csv(path string) {
	mut b := []string{cap: kernel_rows + 1}
	b << 'id6,v1,v2,v3'
	for i in 0 .. kernel_rows {
		b << '${(i * 7919) % 30000 + 1},${i % 5 + 1},${(i * 31) % 15 + 1},${(i * 17) % 89}.25'
	}
	os.write_file(path, b.join('\n') + '\n') or { panic(err) }
}

fn manykey_trace(cx string, out string, csv string, home string, workers int) (string, string) {
	trace_f := os.join_path(home, 'trace${workers}')
	r := os.execute('env -i HOME=${os.quoted_path(home)} PATH= CX_NATIVE_TRACE=1 CX_FUSED_WORKERS=${workers} ${os.quoted_path(out)} ${os.quoted_path(csv)} 2>${os.quoted_path(trace_f)}')
	assert r.exit_code == 0, 'OUT at ${workers} workers failed: ${r.output}'
	return r.output, os.read_file(trace_f) or { '' }
}

fn test_cx_build_native_trained_at_many_workers_links_the_int_fold_kernel_for_one_worker() {
	if !kit_ok() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-k339-g5-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'g5.cx')
	csv := os.join_path(dir, 'g5.csv')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/json' as=json]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$ans [?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3]}]]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] \"err\"]] [\$env:exit 0]]]") or {
		panic(err)
	}
	manykey_csv(csv)
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(csv)}')
	assert direct.exit_code == 0, 'cx interpreted failed: ${direct.output}'
	for off in [false, true] {
		out := os.join_path(dir, if off { 'g5off' } else { 'g5' })
		sw := if off { ' CX_FA_ISUM_TRAIN=0' } else { '' }
		b := os.execute('env CX_FUSED_WORKERS=3${sw} ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(csv)}')
		assert b.exit_code == 0, 'cx build --native failed: ${b.output}'
		o1, t1 := manykey_trace(cx, out, csv, home, 1)
		o3, _ := manykey_trace(cx, out, csv, home, 3)
		assert o1 == direct.output, 'OUT at one worker (train switch off ${off}) answered ${o1.limit(160)}, cx ${direct.output.limit(160)}'
		assert o3 == direct.output, 'OUT at three workers (train switch off ${off}) answered ${o3.limit(160)}, cx ${direct.output.limit(160)}'
		if off {
			assert t1.contains('kernel fa-isum') && t1.contains('not linked'), 'the control: OUT at one worker found a fa-isum unit the route-only training never made: ${t1}'
		} else {
			assert t1.contains('kernel fa-isum') && t1.contains(' linked'), 'OUT at one worker ran no fa-isum unit: ${t1}'
			assert !t1.contains('not linked'), 'OUT at one worker found no linked fa-isum unit for a chunk shape: ${t1}'
		}
	}
	assert !os.exists(os.join_path(home, '.cache', 'cx-native')), 'OUT wrote the native cache'
}
