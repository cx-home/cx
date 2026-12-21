@[has_globals]
module code

import cx
import hash
import math
import os
import sync
import sync.stdatomic
import time

// fused_agg.v — the aggregate kernels of the fused pass (cx-core-code#162; cx-core-data
// cx-core-data:spec/02-working/columnar.md §5.3, §5.6).
//
// A grouped comprehension over a shaped record list whose rest is one map-literal yield of the
// group's key, its count and aggregates of its columns (or a [?str], or a tuple of them: one sequence
// per group, cx-core-code#163 lever 12),
//
//   [?for [in $r $d] [= $v1 $r.v1] [= $v3 $r.v3] [group-by $r.id3]
//         [yield {id3: $key, v1: [$sum $group/v1], v3: [$math:mean $group/v3]}]]
//
// answers with no node per value: each worker finds its chunk range's groups from the key columns'
// codes (a dictionary index, an int), the ranges merge in chunk order into the groups in
// first-appearance order, an int sum folds per range and merges exactly (the left fold's every
// prefix checked), and a column any other aggregate reads is laid out per group in row order and
// folded per group, the groups in parallel — the walker's left fold over the same values in the
// same order (owner's D3 (c), 2026-10-21). The answer's columns are written whole: a key gathered
// at each group's first row (its dictionary kept), the aggregates as typed columns.
//
// The fields it computes: `$key` (one key), `[$nth $key i]`, `$count`, and over a plain int or
// float column `[$sum $group/X]`, `[$math:mean …]`, `[$math:median …]`, `[$math:stddev …]`,
// `[$max …]`, `[$min …]`, and over a plain int column `[$count [$distinct $group/X]]`
// (cx-core-code#163 lever 12). Anything else — another clause after the barrier, another field, a key
// that is not a plain dictionary text or int column, a cast, a null, an int sum that overflows, a
// NaN or a signed zero where an order decides — leaves the comprehension to the grouped pass of
// fused_list.v (and the walker), before anything is answered.

// probe (https://github.com/cx-home/cx-core-code/issues/270, CX_FA_PHASES=1): the run route's phase stamps
__global g_fa_ph = [8]i64{}
__global g_fa_pq = [12]i64{}

const fa_phases = os.getenv('CX_FA_PHASES') == '1'

__global (
	// g_fa_map_runs: the [?to-map]s of a grouping the aggregate kernels built from the groups (a test reads
	// it); g_fa_map_comp: the clauses of the comprehension a [?to-map] being evaluated holds as its one
	// source (eval_to_map_directive), else nil; g_fa_map_done: that comprehension answered the map itself
	g_fa_map_runs u64
	g_fa_map_comp voidptr
	g_fa_map_done bool
	// g_fa_dense_runs: the groupings by one narrow int key that folds nothing grouped by the key's
	// offset, one walk over the rows (fused_agg_dense.v; a test reads it)
	g_fa_dense_runs u64
	// g_fa_dense_par: the dense groupings grouped on the workers (fa_dense_groups_par,
	// cx-core-code#309; a test reads it)
	g_fa_dense_par u64
	// g_fa_run_groups: the groupings by one int key that arrives in non-decreasing order whose
	// groups were found as the key's runs, no hash table (cx-core-code#309; a test reads it)
	g_fa_run_groups u64
	// g_fa_run_keys: the [?to-map]s of such a grouping whose table took the groups' keys from the
	// run pass (FaGroups.dkeys), no key cell gathered; g_fa_run_sized: the ranges of a run pass
	// that sized their groups' arrays from their first chunk's groups (cx-core-code#309;
	// fused_run_keys_test.v)
	g_fa_run_keys  u64
	g_fa_run_sized u64
	// g_fa_top_sorts: the orders with a small [limit] whose first groups were kept by one walk
	// (fa_top_groups, cx-core-code#309; fused_top_groups_test.v)
	g_fa_top_sorts u64
	// g_fa_pres_maps: the [?to-map]s of a dense grouping with a literal value answered as a lazy map
	// with a presence table beside it (fa_pres_to_map; a test reads it)
	g_fa_pres_maps u64
	// g_to_map_int_entries: [?to-map]'s entries built from an int key's value (eval.v; a test reads it)
	g_to_map_int_entries u64
	// g_fa_ord_text_keys: the [order-by] keys of an aggregate answer read as the strings of a text key
	// column and compared as strings, no node per group (cx-core-code#272 q16; a test reads it)
	g_fa_ord_text_keys u64
	// g_fa_ord_packed: the aggregate answers whose groups were sorted by one packed u64 key each
	// (fa_sort_packed; a test reads it)
	g_fa_ord_packed u64
	// g_fused_agg_runs: the comprehensions the aggregate kernels answered (a test reads it)
	g_fused_agg_runs      u64
	// g_projected_columns: the [select …]/[rename …] projections applied to an answer held in
	// columns — its chunks' columns picked, ordered and named, no record rebuilt (cx-core-code#262;
	// a test reads it)
	g_projected_columns   u64
	// g_fa_answer_par_runs: the aggregate answers whose chunks the workers wrote (a test reads it)
	g_fa_answer_par_runs  u64
	// g_fa_intern_part_runs: the text key parts the workers coded by hash partition — fa_intern's
	// partition walks, or a one-part key's runs (fa_intern_runs) (a test reads it)
	g_fa_intern_part_runs u64
	// g_fa_int_index_runs: the passes in which a narrow int key found groups by value (a test reads it)
	g_fa_int_index_runs   u64
	// g_fa_part_intern_runs: the partitioned passes whose groups were a one-part text key's intern
	// partitions (a test reads it)
	g_fa_part_intern_runs u64
	// g_fa_part_rank_steps: the steps the partitioned pass took to rank its groups (a test reads it)
	g_fa_part_rank_steps  u64
	// g_fa_intern_offset_reads: the plain utf8 rows the hash-partitioned intern read at their
	// offsets in the chunk's bytes, no string built (each such row twice: hashed, then coded; a
	// test reads it)
	g_fa_intern_offset_reads u64
	// g_fa_table_late_grows: the group tables a partitioned pass grew after its partition's first
	// fa_size_probe rows (a test reads it)
	g_fa_table_late_grows u64
	// g_fa_table_sized: the group tables a partitioned pass sized once from its partition's rows (a
	// test reads it)
	g_fa_table_sized      u64
	// g_fa_table_grows: the group tables grown past their size by a find (FaTable.grow, and the run
	// route's partition tables in fa_irun_fold; a test reads it: cx-core-code#273 piece P4, a pass
	// sized from its selection's count grows none)
	g_fa_table_grows      u64
	// g_fused_sum_filter_runs: the [$sum] calls of a filtered comprehension the columns answered
	// (a test reads it)
	g_fused_sum_filter_runs u64
	// g_fused_sum_filter_passes: the loops a filtered sum ran over all of a chunk.s rows, one per chunk per
	// worker range (a test reads it)
	g_fused_sum_filter_passes u64
	// g_fa_part_cell_gathers: the cells a partitioned pass read from the chunks by partition entry
	// (one text key's partitions carry their rows' cells in the runs instead: a test reads it)
	g_fa_part_cell_gathers u64
	// g_fa_run_fill_bytes: the bytes a one-part text key's run route (fa_intern_runs, fa_irun_fold, fa_part_groups)
	// zero-filled in arrays whose every slot it then writes (a test reads it)
	g_fa_run_fill_bytes u64
	// g_fa_run_laid_cells: the cells a one-part text key's partition walk (fa_irun_fold) laid out per
	// group after its walk (a test reads it)
	g_fa_run_laid_cells u64
	// g_fa_pack_index_runs: the passes in which a packed tuple key of few codes found its groups at
	// the code (fa_pack_span; a test reads it)
	g_fa_pack_index_runs u64
	// g_fa_gid_direct: the chunk-range passes whose scan wrote each row's group once, at the row's
	// slot of the range's row-group array (no chunk buffer copied into it; a test reads it)
	g_fa_gid_direct u64
	// g_fa_place_joint: the chunk-range passes that placed their laid-out columns in one walk over
	// the rows (fa_place_joint; a test reads it)
	g_fa_place_joint u64
	// g_fa_lay_unfilled: the per-group layouts the chunk-range pass allocated without a zero fill (a
	// test reads it)
	g_fa_lay_unfilled u64
	// g_fa_median_selects: the groups whose median the fold found by selection (fa_median; a test reads it)
	g_fa_median_selects u64
	// g_fa_scratch_maps: the arrays a pass took as paged scratch (fa_scratch: mapped in pieces, not
	// from the heap), g_fa_scratch_live: those not yet released — 0 after every pass — and
	// g_fa_scratch_min: the least bytes of such an array when not 0 (else fa_scratch_min), which is
	// then the piece's bytes too (a test sets it and reads the two counters)
	g_fa_scratch_maps u64
	g_fa_scratch_live u64
	g_fa_scratch_min  int
	// g_fa_scratch_pieces: the pieces of fa_scratch_piece bytes the passes mapped (each piece one
	// mmap call on the address space's one lock; https://github.com/cx-home/cx-core-code/issues/270
	// slice 4c-c — a test reads it)
	g_fa_scratch_pieces u64
	// g_fa_packed_key_runs: the passes whose tuple key was packed into one code (fused_agg_pack.v; a test reads it)
	g_fa_packed_key_runs u64
	// g_fa_fanned_runs: the passes whose packed key, near-unique in the first chunk, was listed in
	// more partitions than workers (fa_part_fan); g_fa_fan_rows: a test's rows a partition, 0 = fa_fan_rows
	g_fa_fanned_runs u64
	// the groupings whose names bound after the group-by evaluated per group (FaOp.post)
	g_fa_post_lets u64
	// g_fa_order_posts: the groupings whose [order-by] read a post output — a field of a name bound
	// after the group-by, a map read of the key (cx-core-code#309, TPC-H q03; a test reads it)
	g_fa_order_posts u64
	// g_fa_post_gets: the names bound after a group-by to [$map:get M $key] of a record map the fused
	// map pass built, read for every group from the list's columns — no entry of M made
	// (cx-core-code#309, TPC-H q03, q10; a test reads it)
	g_fa_post_gets u64
	// g_fa_direct_maps: the [?to-map]s of a grouping by one int key whose kept table is indexed by the
	// key itself, one slot a key value in [min, max] (cx-core-code#309, TPC-H q21; a test reads it)
	g_fa_direct_maps u64
	// g_fa_having_par: the groupings whose [where]s after the group-by were judged on the workers
	// (cx-core-code#309, TPC-H q18; a test reads it); g_fa_having_min: a test's groups a worker, 0 =
	// fa_having_min_groups
	g_fa_having_par u64
	g_fa_having_min int
	g_fa_fan_rows    int
)

enum FaOp {
	key
	nth
	count
	sum
	mean
	median
	stddev
	max
	min
	arith // [- A B], [+ A B], [* A B] of two other outputs
	top   // [?for-array [in $v $group/X] [order-by $v desc] [take N] [yield $v]]: an array
	corr  // [$math:correlation $group/X $group/Y]
	alias // a [?let] name: output `a`'s value
	ndistinct // [$count [$distinct $group/X]] of an int column (cx-core-code#163 lever 12)
	// kcast: [cast $key :int] / [cast [$nth $key i] :int] (cx-core-code#272, TPC-H q08 / q09's
	// year): the key part's cell at the group's first row as the walker casts it (cast_to_int)
	kcast
	// post: an expression of $key, the names bound after the group-by and names from outside the
	// comprehension — bindings, field paths of them, [$map:get M K] (cx-core-code#163, TPC-H q10's
	// [= $c [$map:get $cust $key]] and its yield's $c.c_name) — evaluated per group as the walker
	// evaluates it (fa_post_eval); `a` is its expression's index in FaPlan.pexprs
	post
}

struct FaOut {
	name   string
	op     FaOp
	part   int  // key, nth: the key part
	col    int  // an aggregate: its read column (index into FaPlan.cols)
	hidden bool // an operand of an arith output, not a field of the answer
	aop    u8   // arith: `+`, `-` or `*`
	a      int  // arith: the operands (indices into FaPlan.outs)
	b      int
	take   int  // top: N
	desc   bool // top: the order
	col2   int  // corr: the second read column
	skip   bool // mean: [$table:agg $group/X :mean {nulls: :skip}] — the column's null cells left out
}

// fa_exact_max — 2^53: every int of at most this magnitude is a double, exactly
const fa_exact_max = i64(1) << 53

struct FaPlan {
mut:
	// runs: the one int key arrives in non-decreasing order over the whole list (fa_runs_asc), so
	// fa_scan opens a group at each change of key and fa_range_groups joins the ranges end to end
	runs bool
	// seg: the segment route (fa_seg_ok), set before the chunk-range pass by eval_for_comp_fused_agg
	seg   bool
	outs  []FaOut
	cols  []int  // the binding clauses (indices into FlPlan.exprs) the aggregates read
	isum  []bool // per read column: an int column only summed or averaged (folded per range, no layout)
	imean []bool // per read column of isum: a mean reads it, so every prefix of its left fold stays
	// within ±2^53, where the walker's float left fold is exact and equals the int sum
	lay   []bool // per read column: laid out per group in row order
	// per read column (else empty): read only by top-N outputs, whose runs the one-worker scan keeps
	// (fused_agg_top_scan.v, cx-core-code#339 T1) — not laid out
	tops []bool
	// per read column: a float column with no null cell read only by [$sum] and [$math:mean], summed
	// in a one-part chunk-range pass's scan as each row's group is found (fa_fsum_plan), not laid
	// out — empty when no column is (https://github.com/cx-home/cx-core-code/issues/339 S5)
	fsc []bool
	// per read column: a run pass reads its distinct counts from the column, not laid out
	// (fused_agg_run_distinct.v, cx-core-code#309)
	rdis []bool
	flt   []bool // per read column: a float column (else int)
	nul   []bool // per read column: null cells, every aggregate reading it skips them (laid out with ok)
	parts []int  // per key part: the field it reads
	kdict []bool // per key part: a dictionary text column (else an int or interned text column)
	ktext []bool // per key part: a text column read through interned codes (columnar.md §5.3)
	// per key part of ktext: each row's code (fa_intern) — equal strings, equal codes; else empty
	tcodes [][]u32
	// a one-part text key interned on more than one worker (the intern route, not the run route): the
	// intern's partitions (each row as its chunk << 16 | its row in the chunk, partition-major, in row
	// order), where each partition starts, and their count (else 0); the partitioned pass reads its
	// groups from them (fa_part_fold with elo >= 0, fk_part_run)
	ipart_ent []u32
	ipart_off []int
	ipart_np  int
	lets   map[string]int // a [?let] yield's names: the outputs they bind
	// the post outputs' expressions (FaOp.post), and per output its value per group (filled by
	// fa_post_eval: a binding's for every group, a yield field's for the groups the answer keeps)
	pexprs []cx.ProgramNode
	postv  [][]cx.Node
	// cx-core-code#309 piece 84 (post_late): per post output whose records are made late, its
	// record source (else nil) and each group's row in it (fa_post_eval, fa_post_late)
	postz   []&FmRec
	postrow [][]int
	// opost: the post outputs an [order-by] key reads (cx-core-code#309): evaluated for every group
	// before the sort, with the names bound after the group-by
	opost []int
	tuple  bool           // the key is a sequence literal: $key is a sequence (of one part too)
	order  []int          // an [order-by] after the group-by: per order key, the output it reads
	// a [limit N] / [take N] of literal counts after the groups' order (cx-core-code#163, TPC-H q10's
	// [order-by $revenue desc] [limit 20]): the first `limit` groups in the answer's order, else -1
	limit int = -1
	odesc  []bool         // per order key: descending
	strp   []FaStrPart    // a [?str] yield: its pieces in order (else the yield is a map literal)
	isstr  bool
	// a sequence-literal yield ($key, …) (cx-core-code#163 lever 12): its items' outputs in order
	seqo  []int
	isseq bool
	// tmap (fused_agg_tuple_map.v, cx-core-code#309): the sequence yield is ($key, FOLD) of a tuple
	// key of int parts under a [?to-map] — answered as the map itself (fa_tuple_to_map), never as
	// sequences ($key a sequence the kernels do not make)
	tmap bool
	// per item of seqo: -1 there is a literal (cx-core-code#272, q04's ($key, true)), its value here
	seqlit []cx.Node
	// a one-part text key of many groups on more than one worker (fa_intern_runs): the key's
	// partition runs — partition-major, in row order, each row as its chunk << 16 | its row in the
	// chunk (irun_ent), its string's hash (irun_hash; the partition's walk writes the row's local
	// code over it) and the read columns' cells (irun_i / irun_f per read column, irun_ok for a
	// column with null cells) — where each partition starts, and their count (else 0). The
	// partitioned pass codes and folds each partition's groups from its run (fa_irun_fold)
	irun_ent  []u32
	irun_hash []u32
	irun_code []i64 // a packed tuple key (fp.pack): each run row's code
	irun_i    [][]i64
	irun_f    [][]f64
	irun_ok   [][]bool
	irun_off  []int
	irun_np   int
	// the one-pass list (fa_irun_blocks): partition p's run is the entry ranges
	// irun_seg[irun_soff[p] .. irun_soff[p + 1]] (lo, hi pairs, in row order); empty: irun_off's
	irun_seg  []int
	irun_soff []int
	irun_scr  FaScratch // the run arrays' pages (fa_scratch), released by fa_runs_release
	// per read column on the runs: every aggregate reading it is a float sum or mean (the left fold
	// from 0.0 in row order) or an int max or min, and it has no null cell, so the partition's walk
	// folds it as it visits each group's rows in row order and lays nothing out (fa_irun_fold)
	irun_walk []bool
	// irun_rec: the partitions fold into one 32-byte record a group (fa_irun_fold_rec;
	// https://github.com/cx-home/cx-core-code/issues/270 design slice 6)
	irun_rec bool
	// cx-core-code#273 slice 2 (fused_sel_agg.v): the selection the run route reads the list
	// through (nil: every row) and the rows it kept, by chunk — written by the count pass, read by
	// the listing pass
	sel      &FaSel     = unsafe { nil }
	sel_kept &FaSelKept = unsafe { nil }
	// cx-core-code#273 piece P4 (fused_sel_agg.v): a selection that keeps at most a quarter of the
	// list — each partition's table and groups sized from its kept rows before the fold (fa_irun_fold)
	sel_sized bool
	// a tuple key packed into one code (fused_agg_pack.v): each part's shift and, for an int part, its base
	pack   bool
	pbits  int // a packed key: the widths' sum (its codes are below 1 << pbits)
	pshift []int
	pbase  []i64
	// the [where]s after the group-by (cx-core-code#272, TPC-H q18's [where [> [$sum $group/q] 300]]):
	// each a comparison of the group's scalar outputs and number literals; a group is answered only
	// when every one holds
	having []FaHaving
}

// FaHaving is one [where [OP A B]] after the group-by: OP one of sf_select_ops (sf_op's code), each
// operand an output (a >= 0, an index into FaPlan.outs) or a number literal (an int, else a float).
struct FaHaving {
	op int
	a  FaHavingArg
	b  FaHavingArg
}

struct FaHavingArg {
	out  int = -1
	flt  bool // a literal: a float
	ival i64
	fval f64
}

// FaStrPart is one piece of a [?str] yield: its literal text, or (out >= 0) the output a hole reads.
struct FaStrPart {
	lit string
	out int = -1
}

// fa_stdlib_call answers the stdlib function a call head names: `sum` / `max` / `min` (the
// builtins, when nothing rebinds them) or `math:F` with `math` an alias of cx-stdlib/math.
fn fa_stdlib_call(raw string, env &MatchEnv) string {
	name := if raw.starts_with('$') { raw[1..] } else { raw }
	if name in ['sum', 'max', 'min', 'avg'] {
		if fused_name_rebound(name, env) {
			fa_why(85)
			return ''
		}
		return name
	}
	idx := name.index(':') or { return '' }
	fname := name[idx + 1..]
	if !isnil(env.state) {
		mut st := unsafe { env.state }
		if m := st.module_alias_get(name[..idx]) {
			if fa_debug {
				eprintln('fused_agg: ${name}: alias name ${m.name} label ${m.label}')
			}
			return match m.name {
				'cx-stdlib/math' { 'math:' + fname }
				'cx-stdlib/table' { 'table:' + fname }
				else { '' }
			}
		}
	}
	if fa_debug {
		eprintln('fused_agg: ${name}: state nil ${isnil(env.state)}, closure ${name in env.closures}, closures ${env.closures.keys().filter(it.contains('mean'))}')
	}
	// the imported function itself: cx-stdlib/math's [?def F … [$math-F $xs…]], cx-stdlib/table's
	// [?def agg … [$table-agg $cells $agg $opts]]
	// cx-private#1934: a QName through the import alias (no copy in env.closures)
	clp := closure_ptr_of(name, env)
	if isnil(clp) {
		return ''
	}
	cl := *clp
	if cl.builtin_name != '' || cl.body_.len != 1 || 'math-' + fname in env.closures
		|| 'table-' + fname in env.closures {
		fa_why(100)
		return ''
	}
	b := cl.body_[0]
	if b is cx.ProgramCall {
		bn := if b.name.starts_with('$') { b.name[1..] } else { b.name }
		if b.args().len == cl.params.len {
			if bn == 'math-' + fname {
				return 'math:' + fname
			}
			if bn == 'table-' + fname {
				return 'table:' + fname
			}
		}
	}
	fa_why(109)
	return ''
}

// fa_plan answers the aggregate plan of `f` (its fused grouped plan `p` over `l`), or none.
fn fa_plan(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, env &MatchEnv) ?FaPlan {
	// the rest: the yield alone, or one [order-by] of the groups before it (columnar.md §5.5), after
	// any [where]s on the groups (cx-core-code#272)
	// the last clauses: [limit N] / [take N] of literal counts (cx-core-code#163, TPC-H q10), the
	// smallest cutting — the walker's buffered path cuts its yields to it (build_for_limit_state)
	mut end := f.clauses.len
	mut lim := -1
	for end > p.barrier + 1 {
		c := f.clauses[end - 1]
		if c.kind !in [.limit, .take] || c.per_group || c.bind != '' {
			break
		}
		ce := c.expr or { break }
		if ce !is cx.ProgramLiteral {
			break
		}
		cl := ce as cx.ProgramLiteral
		if cl.kind != .int_lit || cl.int_val() < 0 {
			break
		}
		if lim < 0 || int(cl.int_val()) < lim {
			lim = int(cl.int_val())
		}
		end--
	}
	mut hav_end := p.barrier + 1
	for hav_end < end && f.clauses[hav_end].kind in [.filter, .binding] {
		hav_end++
	}
	has_ord := hav_end + 1 == end && f.clauses[hav_end].kind == .order_by
	if (hav_end != end && !has_ord) || f.yield_form != .sequence || l.flags != 0 {
		fa_why(115)
		return none
	}
	if _ := f.yield_value {
		fa_why(118)
		return none
	}
	// a [?let [= $c E]… BODY] yield: each E an output, BODY the map literal
	mut body := f.yield
	mut let_names := []string{}
	mut let_exprs := []cx.ProgramNode{}
	if body is cx.ProgramDirective && (body as cx.ProgramDirective).name != 'str' {
		d := body as cx.ProgramDirective
		if d.name != 'let' || d.path().len > 0 || d.slots().len < 2 || !isnil(d.pre()) {
			fa_why(127)
			return none
		}
		for si, sl in d.slots() {
			if sl.kind != .positional {
				fa_why(131)
				return none
			}
			if si == d.slots().len - 1 {
				body = sl.value
				break
			}
			bv := sl.value
			if bv !is cx.ProgramLiteral {
				fa_why(139)
				return none
			}
			bl := bv as cx.ProgramLiteral
			if bl.kind != .cx_element || bl.name() != '=' || bl.items().len != 2 || bl.slots().len != 0
				|| bl.attrs().len != 0 || !isnil(bl.x()) {
				fa_why(144)
				return none
			}
			nb := bl.items()[0]
			if nb !is cx.ProgramBinding {
				fa_why(148)
				return none
			}
			b := nb as cx.ProgramBinding
			if b.path().len > 0 || b.type_test() != '' || b.is_rest() || b.name == '_' {
				fa_why(152)
				return none
			}
			bn := if b.name.starts_with('$') { b.name[1..] } else { b.name }
			if bn in ['key', 'count', 'group'] || bn in let_names || bn in p.names {
				fa_why(156)
				return none
			}
			let_names << bn
			let_exprs << bl.items()[1]
		}
	}
	// the body: a map literal of the outputs, or a [?str] of literal text and outputs
	mut fp := FaPlan{
		limit: lim
	}
	if body is cx.ProgramDirective {
		sd := body as cx.ProgramDirective
		if sd.name != 'str' || sd.path().len > 0 || !isnil(sd.pre()) || sd.slots().len == 0 {
			fa_why(160)
			return none
		}
		fp.isstr = true
	} else if body !is cx.ProgramLiteral {
		fa_why(163)
		return none
	} else {
		yl := body as cx.ProgramLiteral
		if yl.kind == .sequence_lit && yl.items().len > 0 && yl.slots().len == 0 && yl.attrs().len == 0 {
			// a tuple of outputs, one sequence per group (cx-core-code#163 lever 12)
			fp.isseq = true
		} else if yl.kind != .map_lit || yl.items().len == 0 || isnil(yl.x())
			|| yl.x().keys.len != yl.items().len || !yl.x().decl_kinds.all(it == '') {
			fa_why(168)
			return none
		}
	}
	kexpr := f.clauses[p.barrier].expr or {
		fa_why(171)
		return none
	}
	fp.tuple = kexpr is cx.ProgramLiteral && kexpr.kind == .sequence_lit
	// the key parts: plain fields, dictionary text or int in every chunk
	for e in p.key {
		if !e.is_field() {
			fa_why(176)
			return none
		}
		fp.parts << e.field
		mut dict := &cx.Column(unsafe { nil })
		mut is_dict := false
		// a text key whose chunks are not all of one dictionary — plain strings in some chunk (a
		// column of many distinct values leaves its dictionary), or dictionaries that are not
		// prefixes of one another — reads interned codes (fa_intern; columnar.md §5.3)
		mut is_text := false
		for ci, ch in l.chunks {
			c := ch.col(e.field)
			if !c.all_valid() {
				fa_why(184)
				return none
			}
			k := c.kind()
			if (k == .dict || k == .utf8) && c.scalar_type() == .string_type {
				if ci > 0 && !is_dict && !is_text {
					fa_why(193)
					return none
				}
				if is_text {
					continue
				}
				if k == .utf8 {
					is_dict = false
					is_text = true
					continue
				}
				d := c.dictionary()?
				if ci == 0 {
					is_dict = true
					dict = d
				} else if d.len() > dict.len() && cx.dict_prefix_of(dict, d) {
					dict = d
				} else if !cx.dict_prefix_of(d, dict) {
					is_dict = false
					is_text = true
				}
			} else if k == .integer && c.scalar_type() == .int_type {
				if is_dict || is_text {
					fa_why(201)
					return none
				}
			} else {
				fa_why(204)
				return none
			}
		}
		fp.kdict << is_dict
		fp.ktext << is_text
		fp.tcodes << []u32{}
	}
	// a binding after the group-by (cx-core-code#272, TPC-H q16's [= $n [$count [$distinct
	// $group/s]]]): a hidden output of the group, its name read as that output by the clauses after it
	for hj in p.barrier + 1 .. hav_end {
		hc := f.clauses[hj]
		if hc.kind != .binding {
			continue
		}
		if _ := hc.pattern {
			fa_why(206)
			return none
		}
		he := hc.expr or {
			fa_why(206)
			return none
		}
		bn := if hc.bind.starts_with('$') { hc.bind[1..] } else { hc.bind }
		if bn == '' || bn == '_' || bn in ['key', 'count', 'group'] || bn in fp.lets || bn in let_names
			|| bn in p.names {
			fa_why(207)
			return none
		}
		o := fa_out_or_post('', he, f, p, mut fp, env)?
		if o.op in [.key, .nth, .kcast, .top] {
			fa_why(208)
			return none
		}
		fp.lets[bn] = fp.outs.len
		fp.outs << FaOut{
			...o
			hidden: true
		}
	}
	for li, ln in let_names {
		o := fa_out_of('', let_exprs[li], p, mut fp, env)?
		if o.op in [.key, .nth, .kcast, .top] {
			fa_why(212)
			return none
		}
		fp.lets[ln] = fp.outs.len
		fp.outs << FaOut{
			...o
			hidden: true
		}
	}
	if fp.isstr {
		// each hole a scalar output ($key only when it is one part); the text as eval_str writes it
		sd := body as cx.ProgramDirective
		for sl in sd.slots() {
			if sl.label == 'lit' {
				lv := sl.value
				if lv !is cx.ProgramLiteral {
					fa_why(225)
					return none
				}
				fp.strp << FaStrPart{
					lit: (lv as cx.ProgramLiteral).str_val()
				}
				continue
			}
			if sl.label != 'hole' {
				fa_why(226)
				return none
			}
			o := fa_out_of('', sl.value, p, mut fp, env)?
			if o.op == .top || (o.op == .key && fp.tuple) {
				fa_why(227)
				return none
			}
			fp.strp << FaStrPart{
				out: fp.outs.len
			}
			fp.outs << FaOut{
				...o
				hidden: true
			}
		}
	} else if fp.isseq {
		// each item a scalar output ($key only when it is one part), the group's sequence of them
		yl := body as cx.ProgramLiteral
		for it in yl.items() {
			// a scalar literal: the walker's value of it, in every group's sequence
			if lv := fa_scalar_lit(it) {
				fp.seqo << -1
				fp.seqlit << lv
				continue
			}
			o := fa_out_of('', it, p, mut fp, env)?
			if o.op == .key && fp.tuple && fp.seqo.len == 0 && yl.items().len == 2
				&& fa_tuple_map_site(f, &fp) {
				// cx-core-code#309 (q20's $shipped): the first of a [?to-map]'s two items, the key a
				// tuple of int parts — the map's own answer (fused_agg_tuple_map.v)
				fp.tmap = true
			} else if o.op == .top || (o.op == .key && fp.tuple) {
				fa_why(229)
				return none
			}
			fp.seqlit << cx.Node{}
			fp.seqo << fp.outs.len
			fp.outs << FaOut{
				...o
				hidden: true
			}
		}
		if fp.tmap {
			// the second item: an int or a float one fold answers (no literal, no key part)
			mut x1 := if fp.seqo.len == 2 { fp.seqo[1] } else { -1 }
			for x1 >= 0 && fp.outs[x1].op == .alias {
				x1 = fp.outs[x1].a
			}
			if x1 < 0 || !fa_tuple_fold(&fp, x1) {
				fa_why(230)
				return none
			}
		}
	} else {
		yl := body as cx.ProgramLiteral
		mut names := []string{}
		for i, key in yl.x().keys {
			kk := if i < yl.x().key_kinds.len { yl.x().key_kinds[i] } else { '' }
			if (kk != '' && kk != 'string') || key in names || !fj_name_key(key) {
				fa_why(224)
				return none
			}
			names << key
			o := fa_out_or_post(key, yl.items()[i], f, p, mut fp, env)?
			fp.outs << o
		}
	}
	// each [where] after the group-by: a comparison of scalar outputs ($key and its parts aside)
	// and number literals, judged per group as the walker judges it (fa_having_keeps)
	for hj in p.barrier + 1 .. hav_end {
		hc := f.clauses[hj]
		if hc.kind == .binding {
			continue
		}
		if _ := hc.pattern {
			fa_why(232)
			return none
		}
		he := hc.expr or {
			fa_why(232)
			return none
		}
		eq := sf_elem(he, sf_select_ops) or {
			fa_why(233)
			return none
		}
		if fused_name_rebound(eq.name(), env) {
			fa_why(233)
			return none
		}
		mut args := []FaHavingArg{}
		for it in eq.items() {
			if it is cx.ProgramLiteral && (it as cx.ProgramLiteral).kind != .cx_element {
				lit := it as cx.ProgramLiteral
				if lit.kind == .int_lit {
					args << FaHavingArg{
						ival: lit.int_val()
					}
					continue
				}
				if lit.kind == .float_lit && lit.data_type() == '' && lit.flt_val() == lit.flt_val() {
					args << FaHavingArg{
						flt:  true
						fval: lit.flt_val()
					}
					continue
				}
				fa_why(235)
				return none
			}
			o := fa_out_of('', it, p, mut fp, env)?
			if o.op in [.key, .nth, .kcast, .top] {
				fa_why(236)
				return none
			}
			args << FaHavingArg{
				out: fp.outs.len
			}
			fp.outs << FaOut{
				...o
				hidden: true
			}
		}
		if args[0].out < 0 && args[1].out < 0 {
			fa_why(237)
			return none
		}
		fp.having << FaHaving{
			op: sf_op(eq.name())
			a:  args[0]
			b:  args[1]
		}
	}
	if has_ord {
		// each order key a scalar output of the group ($key only when it is one part): the groups
		// sort by them as the walker's [order-by] sorts its group frames
		ob := f.clauses[hav_end]
		if _ := ob.expr {
			fa_why(228)
			return none
		}
		if ob.order_keys.len == 0 {
			fa_why(229)
			return none
		}
		for ok in ob.order_keys {
			if ok.direction !in ['', 'asc', 'desc'] {
				fa_why(230)
				return none
			}
			// cx-core-code#309 (TPC-H q03's `$o.o_orderdate`): a key the kernels do not fold is a
			// post output (fa_post_reads), evaluated for every group before the sort — not under a
			// yield that binds its own names (fp.lets holds those too, and the order sees none)
			o := if let_names.len == 0 && !fa_order_post_off {
				fa_out_or_post('', ok.expr, f, p, mut fp, env)?
			} else {
				fa_out_of('', ok.expr, p, mut fp, env)?
			}
			if o.op == .top || (o.op == .key && fp.tuple) {
				fa_why(231)
				return none
			}
			fp.order << fp.outs.len
			fp.odesc << (ok.direction == 'desc')
			fp.outs << FaOut{
				...o
				hidden: true
			}
		}
	}
	// a post output is a record field of the answer, a name a later post reads or an [order-by] key
	// (cx-core-code#309): a [where] operand, an arith operand, a [?str] hole or a sequence item that reads one leaves the
	// walker the comprehension, as does a tuple key ($key a sequence the kernels do not make)
	if fp.pexprs.len > 0 {
		if fp.tuple || fp.isstr || fp.isseq {
			fa_why(690)
			return none
		}
		for oi in fp.order {
			if fa_root_op(&fp, oi) == .post {
				if let_names.len > 0 || fa_order_post_off {
					fa_why(691)
					return none
				}
				// an order key that is a post output: evaluated with the names bound after the
				// group-by (fa_post_eval's first pass), its values the sort's nodes (fa_ord_key)
				mut r := oi
				for fp.outs[r].op == .alias {
					r = fp.outs[r].a
				}
				if r !in fp.opost {
					fp.opost << r
				}
			}
		}
		for h in fp.having {
			if (h.a.out >= 0 && fa_root_op(&fp, h.a.out) == .post)
				|| (h.b.out >= 0 && fa_root_op(&fp, h.b.out) == .post) {
				fa_why(692)
				return none
			}
		}
		for o in fp.outs {
			if o.op == .arith && (fa_root_op(&fp, o.a) == .post || fa_root_op(&fp, o.b) == .post) {
				fa_why(693)
				return none
			}
		}
	}
	// the read columns: plain int or float columns with no null, or null cells only where every
	// aggregate reading the column skips them — $sum, $min and $max leave a null out and answer
	// null over a group of nulls only (code.md's null table, cx-core-code#263), a mean only with
	// {nulls: :skip}; no absent cell
	for ri, j in fp.cols {
		e := p.exprs[j]
		if !e.is_field() {
			fa_why(234)
			return none
		}
		skips := !fp.outs.any(it.op !in [.key, .nth, .kcast, .count, .arith, .alias, .post, .sum, .min, .max]
			&& !it.skip && (it.col == ri || (it.op == .corr && it.col2 == ri)))
		mut flt := false
		mut nul := false
		for ci, ch in l.chunks {
			c := ch.col(e.field)
			if c.absent_count() != 0 || (c.null_count() != 0 && !skips) {
				fa_why(240)
				return none
			}
			nul = nul || c.null_count() != 0
			k := c.kind()
			is_f := k == .float64 && c.scalar_type() == .float_type
			is_i := k == .integer && c.scalar_type() == .int_type
			if !is_f && !is_i {
				fa_why(246)
				return none
			}
			if ci == 0 {
				flt = is_f
			} else if flt != is_f {
				fa_why(251)
				return none
			}
		}
		fp.flt << flt
		fp.nul << nul
	}
	// an int column read only by $sum and mean folds per range; every other read column is laid
	// out. A mean of ints is the walker's float left fold over the cells it reads; while every
	// prefix sum is an int of at most 2^53 in magnitude each step of that fold is exact, so the
	// fold equals the int sum, and the mean is that sum over the cells' count (cx-core-code#168,
	// cx-platform-store#30: no per-group layout of the column)
	fp.isum = []bool{len: fp.cols.len}
	fp.imean = []bool{len: fp.cols.len}
	fp.lay = []bool{len: fp.cols.len}
	for ci in 0 .. fp.cols.len {
		mut only_sum := !fp.flt[ci]
		for o in fp.outs {
			if o.op == .corr && o.col2 == ci {
				only_sum = false
			}
			if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || o.col != ci {
				continue
			}
			if o.op == .mean {
				fp.imean[ci] = true
			} else if o.op != .sum {
				only_sum = false
			}
			// a median over ints answers an int or a float by the count's parity: the
			// grouped pass's columns hold both kinds
			if o.op == .median && !fp.flt[ci] {
				fa_why(274)
				return none
			}
			// distinct floats: a NaN and a signed zero are the walker's equality's
			if o.op == .ndistinct && fp.flt[ci] {
				fa_why(275)
				return none
			}
		}
		fp.isum[ci] = only_sum
		if !only_sum {
			fp.imean[ci] = false
		}
		fp.lay[ci] = !only_sum
	}
	return fp
}

// fa_out_or_post answers fa_out_of's output for `e`, or else a post output (FaOp.post) when `e` reads
// only what fa_post_reads takes; none when it is neither. A refused fa_out_of leaves the plan's
// outputs and read columns as it found them.
fn fa_out_or_post(name string, e cx.ProgramNode, f cx.ProgramForComp, p &FlPlan, mut fp FaPlan, env &MatchEnv) ?FaOut {
	n0 := fp.outs.len
	c0 := fp.cols.len
	if o := fa_out_of(name, e, p, mut fp, env) {
		return o
	}
	fp.outs.trim(n0)
	fp.cols.trim(c0)
	if !fa_post_reads(e, f, &fp, env) {
		fa_why(767)
		return none
	}
	fp.pexprs << e
	return FaOut{
		name: name
		op:   .post
		a:    fp.pexprs.len - 1
	}
}

// fa_post_reads answers whether `e` is a post output's expression: $key (one part), a name bound
// after the group-by (fp.lets), or a name from outside the comprehension — each with field steps —
// a scalar literal, or a [$map:get M K] of those (cx-stdlib/map's `get` through its import alias, not
// rebound). Every one reads and writes nothing else, so evaluating it per group is the walker's
// value and an evaluation the kernels give up leaves no effect behind. $count, $group, a name the
// comprehension binds (its rows) and a computed step answer false.
fn fa_post_reads(e cx.ProgramNode, f cx.ProgramForComp, fp &FaPlan, env &MatchEnv) bool {
	match e {
		cx.ProgramBinding {
			if e.type_test() != '' || e.is_rest() {
				return false
			}
			for st in e.path() {
				if st.computed_name != '' {
					return false
				}
			}
			bn := if e.name.starts_with('$') { e.name[1..] } else { e.name }
			if bn == 'key' {
				return !fp.tuple
			}
			if bn in fp.lets {
				return true
			}
			if bn in ['', '_', 'count', 'group'] {
				return false
			}
			for c in f.clauses {
				if _ := c.pattern {
					return false
				}
				cb := if c.bind.starts_with('$') { c.bind[1..] } else { c.bind }
				if cb == bn {
					return false
				}
			}
			_ := env.bind_get(bn) or { return false }
			return true
		}
		cx.ProgramCall {
			if e.path().len > 0 || e.fallible() || e.must_succeed() || e.arg_labels().any(it != '')
				|| e.args().len != 2 || !sp_is_map_get(e.name, env) {
				return false
			}
			for a in e.args() {
				if !fa_post_reads(a, f, fp, env) {
					return false
				}
			}
			return true
		}
		cx.ProgramLiteral {
			if _ := fa_scalar_lit(cx.ProgramNode(e)) {
				return true
			}
			return false
		}
		else {
			return false
		}
	}
}

// fa_root_op answers the op of the output that output oi names (through its aliases).
fn fa_root_op(fp &FaPlan, oi int) FaOp {
	mut x := oi
	for fp.outs[x].op == .alias {
		x = fp.outs[x].a
	}
	return fp.outs[x].op
}

// fa_post_eval evaluates the post outputs (FaOp.post) for the groups gs: those a name binds after the
// group-by when `lets` (every group, in the outputs' order, as the walker binds them before its
// [where]s and [order-by]), else the yield's fields (the groups the answer keeps). Each group's
// env is the comprehension's with $key its key and every name bound after the group-by its value.
// None — the walker's — when an evaluation refuses or answers an error or an absence (a missing
// lookup: the walker's binding or field of an absence is its own to answer).
fn fa_post_eval(mut fp FaPlan, g &FaGroups, answers []&FaAnswer, l &cx.ShapedRecordList, env &MatchEnv, gs []int, lets bool) ? {
	if lets && fp.postz.len > 0 {
		// a late read of an earlier pass of this plan is not this one's (piece 84)
		fp.postz = []&FmRec{}
	}
	mut isl := []bool{len: fp.outs.len}
	mut lnames := []string{}
	mut louts := []int{}
	for nm, oi in fp.lets {
		isl[oi] = true
		lnames << nm
		louts << oi
	}
	// an [order-by]'s post keys are every group's too (the sort reads them)
	for oi in fp.opost {
		isl[oi] = true
	}
	mut todo := []int{}
	for oi, o in fp.outs {
		if o.op == .post && isl[oi] == lets {
			todo << oi
		}
	}
	if todo.len == 0 {
		return
	}
	if fp.postv.len < fp.outs.len {
		fp.postv = [][]cx.Node{len: fp.outs.len}
	}
	for oi in todo {
		if fp.postv[oi].len < g.n {
			fp.postv[oi] = []cx.Node{len: g.n}
		}
	}
	rows := gs.map(g.first[it])
	mut fenv := env.clone_frame_sharing_closures()
	// cx-core-code#309 (q03's [= $o [$map:get $open $key]], q10's $c): a [$map:get M $key] of a
	// record map the fused map pass built is each group's record read from the list by the key's
	// row (fm_rec_row) — the entry's value, as fm_entries makes it — and no entry of M is made
	mut gets := []&FmRec{len: fp.outs.len, init: unsafe { nil }}
	mut ngets := 0
	if !fa_post_get_off {
		for oi in todo {
			if z := fa_post_get_of(fp.pexprs[fp.outs[oi].a], fp, env) {
				gets[oi] = z
				ngets++
			}
		}
	}
	// cx-core-code#309 piece 84 (post_late): when every binding here is such a record read and no
	// [where] after the group-by or [order-by] reads one, each group's key is looked up (a key M
	// does not hold is the walker's, as before) and its row kept; the records are made for the
	// groups the answer keeps (fa_post_late) — q10's \$c, a customer record for each of ~38,000
	// groups before its [limit 20]
	// cx-core-code#309 piece 108 (post_field): an [order-by] key that is one field of such a
	// binding ($o.o_orderdate) is the cell of the row the binding's lookup found (fa_post_field_of,
	// fa_post_cell) — with every order key so, the records are made late all the same (q03: a
	// record and an evaluation for each of ~11,600 groups before its [limit 10])
	mut pfx := []int{len: fp.outs.len, init: -1}
	mut pfj := []int{len: fp.outs.len, init: -1}
	mut nfld := 0
	if lets && ngets > 0 && fp.opost.len > 0 && fp.having.len == 0 && !fa_post_field_env_off
		&& !g_fa_post_field_off {
		for oi in fp.opost {
			if oi < gets.len && isnil(gets[oi]) {
				if xo, j := fa_post_field_of(fp.pexprs[fp.outs[oi].a], fp, gets, oi) {
					pfx[oi] = xo
					pfj[oi] = j
					nfld++
				}
			}
		}
		if nfld != fp.opost.len {
			nfld = 0
		}
	}
	late := lets && ngets + nfld == todo.len && (fp.opost.len == 0 || nfld == fp.opost.len)
		&& fp.having.len == 0 && !fa_post_late_env_off && !g_fa_post_late_off
	if late {
		fp.postz = []&FmRec{len: fp.outs.len, init: unsafe { nil }}
		if fp.postrow.len < fp.outs.len {
			fp.postrow = [][]int{len: fp.outs.len}
		}
		for oi in todo {
			fp.postz[oi] = gets[oi]
			fp.postrow[oi] = []int{len: g.n, init: -1}
		}
	}
	mut gparts := []i64{len: 1}
	mut got := false
	mut fld := false
	for lo := 0; lo < gs.len; lo += cx.chunk_rows_max {
		hi := if lo + cx.chunk_rows_max < gs.len { lo + cx.chunk_rows_max } else { gs.len }
		kc := l.gather_field(fp.parts[0], rows[lo..hi])?
		kint := ngets > 0 && kc.kind() == .integer && kc.scalar_type() == .int_type && kc.all_valid()
		for x in lo .. hi {
			gi := gs[x]
			if ngets < todo.len || !kint {
				fenv.bind_set('key', kc.cell(x - lo))
			}
			for oi in todo {
				if kint && !isnil(gets[oi]) {
					z := gets[oi]
					row := fm_rec_row(z, kc.int_value(x - lo), mut gparts)
					if row < 0 {
						// a key M does not hold: the walker's absence, its to answer
						if fa_debug {
							eprintln('fused_agg: a post [$map:get] missed its key')
						}
						return none
					}
					if late {
						fp.postrow[oi][gi] = row
						got = true
						continue
					}
					fp.postv[oi][gi] = z.l.record(row)
					got = true
					continue
				}
				if late && nfld > 0 && pfj[oi] >= 0 {
					// piece 108: the field's cell at the row its binding found for this group (a
					// group whose binding was evaluated — a key column not ints — has no row)
					frow := fp.postrow[pfx[oi]][gi]
					if frow >= 0 {
						fp.postv[oi][gi] = fa_post_cell(gets[pfx[oi]].l, pfj[oi], frow) or {
							return none
						}
						fld = true
						continue
					}
				}
				// the names bound after the group-by: a binding sees those before it, a field all
				for li, nm in lnames {
					bo := louts[li]
					if lets && bo >= oi {
						continue
					}
					mut r := bo
					for fp.outs[r].op == .alias {
						r = fp.outs[r].a
					}
					v := if fp.outs[r].op == .post {
						fp.postv[r][gi]
					} else if answers[r].nul.len > 0 && answers[r].nul[gi] {
						cx.mk_null()
					} else {
						fa_node_at(fp, g, answers, []&cx.Column{}, r, gi)
					}
					fenv.bind_set(nm, v)
				}
				v := eval_node(fp.pexprs[fp.outs[oi].a], mut fenv) or {
					if fa_debug {
						eprintln('fused_agg: a post output refused: ${err.msg()}')
					}
					return none
				}
				if is_err_value(v) || is_absence_node(v) {
					if fa_debug {
						eprintln('fused_agg: a post output answered ${if is_err_value(v) { 'an error' } else { 'an absence' }} (key ${kc.cell(x - lo).str().limit(40)})')
					}
					return none
				}
				fp.postv[oi][gi] = v
			}
		}
	}
	if got {
		g_fa_post_gets++
	}
	if fld {
		g_fa_post_field++
	}
	if lets {
		g_fa_post_lets++
	}
}

// g_fa_post_late counts the groupings whose record bindings were made for the kept groups alone
// (piece 84, fused_map_rec_lazy_test.v). fa_post_late_env_off (CX_FUSED_POST_LATE=0) and
// g_fa_post_late_off (a test's): every group's record made before the [where]s and the
// [order-by], as before (a measurement reads both).
__global g_fa_post_late = u64(0)
__global g_fa_post_late_off = false

const fa_post_late_env_off = os.getenv('CX_FUSED_POST_LATE') == '0'

// fa_post_late makes the records of the post outputs fa_post_eval looked up late (FaPlan.postz)
// for the groups gs the answer keeps, from each group's row; the other groups' values stay unmade
// (nothing reads them: no [where] after the group-by or [order-by] reads such a binding).
fn fa_post_late(mut fp FaPlan, gs []int) {
	if fp.postz.len == 0 {
		return
	}
	mut any := false
	for oi, z in fp.postz {
		if isnil(z) {
			continue
		}
		rows := fp.postrow[oi]
		for gi in gs {
			r := rows[gi]
			if r >= 0 {
				fp.postv[oi][gi] = z.l.record(r)
				any = true
			}
		}
	}
	fp.postz = []&FmRec{}
	if any {
		g_fa_post_late++
	}
}

// fa_post_get_off (CX_FUSED_POST_GET=0): a name bound after the group-by to [$map:get M $key] is
// the walker's evaluation for every group, as before (cx-core-code#309; a measurement reads both)
const fa_post_get_off = os.getenv('CX_FUSED_POST_GET') == '0'

// fa_post_get_of answers the record source of post expression `e` when it is [$map:get M $key] as
// written — cx-stdlib/map's `get` through its import alias (fa_post_reads judged the call), M a
// name from outside the comprehension with no step, bound to a map whose records the fused map
// pass keeps by its int key (fl_pre_rec_find), the grouping's key one part — with its key slots
// placed; none for anything else, the walker's evaluation.
fn fa_post_get_of(e cx.ProgramNode, fp &FaPlan, env &MatchEnv) ?&FmRec {
	if fp.tuple || fp.parts.len != 1 || e !is cx.ProgramCall {
		return none
	}
	c := e as cx.ProgramCall
	if c.path().len > 0 || c.fallible() || c.must_succeed() || c.arg_labels().any(it != '') || c.args().len != 2
		|| !sp_is_map_get(c.name, env) {
		return none
	}
	a0 := c.args()[0]
	a1 := c.args()[1]
	if a0 !is cx.ProgramBinding || a1 !is cx.ProgramBinding {
		return none
	}
	mb := a0 as cx.ProgramBinding
	kb := a1 as cx.ProgramBinding
	if mb.path().len > 0 || mb.type_test() != '' || mb.is_rest() || kb.path().len > 0 || kb.type_test() != ''
		|| kb.is_rest() {
		return none
	}
	mn := if mb.name.starts_with('$') { mb.name[1..] } else { mb.name }
	kn := if kb.name.starts_with('$') { kb.name[1..] } else { kb.name }
	if kn != 'key' || mn in fp.lets || mn in ['', '_', 'key', 'count', 'group'] {
		return none
	}
	mv := env.bind_get(mn) or { return none }
	if !mv.is_map_node() {
		return none
	}
	z := fl_pre_rec_find(mv) or { return none }
	mut zm := unsafe { z }
	if !fm_rec_rows(mut zm) {
		return none
	}
	return z
}

// fa_out_of answers yield field `name`'s computation, or none.
fn fa_out_of(name string, e cx.ProgramNode, p &FlPlan, mut fp FaPlan, env &MatchEnv) ?FaOut {
	if e is cx.ProgramBinding {
		if e.path().len > 0 || e.type_test() != '' || e.is_rest() {
			fa_why(287)
			return none
		}
		if e.name == 'key' || e.name == '\$key' {
			return FaOut{
				name: name
				op:   .key
			}
		}
		if e.name == 'count' || e.name == '\$count' {
			return FaOut{
				name: name
				op:   .count
			}
		}
		bn := if e.name.starts_with('$') { e.name[1..] } else { e.name }
		if ix := fp.lets[bn] {
			return FaOut{
				name: name
				op:   .alias
				a:    ix
			}
		}
		fa_why(309)
		return none
	}
	if e is cx.ProgramLiteral {
		// [cast $key :int] / [cast [$nth $key i] :int]: a key part cast per group (kcast)
		if arg, kind := fl_cast_arg(e) {
			if kind != 'int' {
				fa_why(314)
				return none
			}
			ko := fa_out_of('', arg, p, mut fp, env)?
			if ko.op !in [.key, .nth] || (ko.op == .key && fp.tuple) {
				fa_why(315)
				return none
			}
			return FaOut{
				name: name
				op:   .kcast
				part: if ko.op == .nth { ko.part } else { 0 }
			}
		}
		// [- A B], [+ A B], [* A B] of two aggregates or counts; [/ A B] of two floats
		// (cx-core-code#272, TPC-H q08's share)
		if e.kind != .cx_element || e.name() !in ['-', '+', '*', '/'] || e.items().len != 2
			|| e.slots().len != 0 || e.attrs().len != 0 || fused_name_rebound(e.name(), env)
			|| !isnil(e.x()) {
			fa_why(316)
			return none
		}
		mut ops := []int{}
		for it in e.items() {
			o := fa_out_of('', it, p, mut fp, env)?
			if o.op in [.key, .nth, .kcast, .top] {
				fa_why(322)
				return none
			}
			ops << fp.outs.len
			fp.outs << FaOut{
				...o
				hidden: true
			}
		}
		return FaOut{
			name: name
			op:   .arith
			aop:  e.name()[0]
			a:    ops[0]
			b:    ops[1]
		}
	}
	if e is cx.ProgramForComp {
		return fa_top_out(name, e, p, mut fp)
	}
	if e !is cx.ProgramCall {
		fa_why(342)
		return none
	}
	c := e as cx.ProgramCall
	if c.name == 'nth' || c.name == '\$nth' {
		return fa_nth_out(name, e, p, env)
	}
	if c.path().len > 0 || c.fallible() || c.must_succeed() || c.arg_labels().any(it != '') {
		fa_why(349)
		return none
	}
	if o := fa_ndistinct_out(name, c, p, mut fp, env) {
		return o
	}
	fname := fa_stdlib_call(c.name, env)
	if fname == '' {
		fa_why(353)
		return none
	}
	if fname == 'math:correlation' {
		if c.args().len != 2 {
			fa_why(357)
			return none
		}
		mut cis := []int{}
		for a in c.args() {
			col := group_plain_column_name(a) or {
				fa_why(361)
				return none
			}
			j := p.names.index(col)
			if j < 0 {
				fa_why(364)
				return none
			}
			mut ci := fp.cols.index(j)
			if ci < 0 {
				ci = fp.cols.len
				fp.cols << j
			}
			cis << ci
		}
		return FaOut{
			name: name
			op:   .corr
			col:  cis[0]
			col2: cis[1]
		}
	}
	if fname == 'table:agg' {
		return fa_table_agg_out(name, c, p, mut fp)
	}
	op := match fname {
		'sum' { FaOp.sum }
		'max' { FaOp.max }
		'min' { FaOp.min }
		'math:mean' { FaOp.mean }
		// cx-core-code#249 (cx pivots): [$avg $group/X] over a plain int or float column is the
		// float mean — the left fold of the values as f64, divided by the count — which is the
		// mean kernel's answer (one running sum and the group's count)
		'avg' { FaOp.mean }
		'math:median' { FaOp.median }
		'math:stddev' { FaOp.stddev }
		else { return none }
	}
	if c.args().len != 1 {
		fa_why(390)
		return none
	}
	col := group_plain_column_name(c.args()[0]) or {
		fa_why(392)
		return none
	}
	j := p.names.index(col)
	if j < 0 {
		fa_why(395)
		return none
	}
	mut ci := fp.cols.index(j)
	if ci < 0 {
		ci = fp.cols.len
		fp.cols << j
	}
	return FaOut{
		name: name
		op:   op
		col:  ci
	}
}

// fa_ndistinct_out answers `[$count [$distinct $group/X]]` — the builtins, neither rebound — as the
// count of the group's distinct values of read column X (cx-core-code#163 lever 12), or none.
fn fa_ndistinct_out(name string, c cx.ProgramCall, p &FlPlan, mut fp FaPlan, env &MatchEnv) ?FaOut {
	if c.name !in ['count', '\$count'] || c.args().len != 1 || c.args()[0] !is cx.ProgramCall {
		return none
	}
	d := c.args()[0] as cx.ProgramCall
	if d.name !in ['distinct', '\$distinct'] || d.args().len != 1 || d.path().len > 0 || d.fallible()
		|| d.must_succeed() || d.arg_labels().any(it != '') || fused_name_rebound('count', env)
		|| fused_name_rebound('distinct', env) {
		return none
	}
	col := group_plain_column_name(d.args()[0]) or { return none }
	j := p.names.index(col)
	if j < 0 {
		return none
	}
	mut ci := fp.cols.index(j)
	if ci < 0 {
		ci = fp.cols.len
		fp.cols << j
	}
	return FaOut{
		name: name
		op:   .ndistinct
		col:  ci
	}
}

// fa_table_agg_out answers `[$table:agg $group/X :mean]` and `[$table:agg $group/X :mean {nulls:
// :skip}]` (table.md §2.3: the mean of the cells, with :skip of the cells that are not null) as a
// mean output, or none: another aggregate, another option or a computed one reads the cells.
fn fa_table_agg_out(name string, c cx.ProgramCall, p &FlPlan, mut fp FaPlan) ?FaOut {
	if c.args().len !in [2, 3] {
		fa_why(470)
		return none
	}
	a := c.args()[1]
	if a !is cx.ProgramLiteral || (a as cx.ProgramLiteral).kind != .atom_lit
		|| (a as cx.ProgramLiteral).str_val() != 'mean' {
		fa_why(475)
		return none
	}
	mut skip := false
	if c.args().len == 3 {
		o := c.args()[2]
		if o !is cx.ProgramLiteral {
			fa_why(481)
			return none
		}
		ol := o as cx.ProgramLiteral
		if ol.kind != .map_lit || isnil(ol.x()) || ol.items().len > 1 || ol.x().keys.len != ol.items().len
			|| !ol.x().decl_kinds.all(it == '') || !ol.x().key_kinds.all(it in ['', 'string']) {
			fa_why(486)
			return none
		}
		if ol.items().len == 1 {
			v := ol.items()[0]
			if ol.x().keys[0] != 'nulls' || v !is cx.ProgramLiteral
				|| (v as cx.ProgramLiteral).kind != .atom_lit
				|| (v as cx.ProgramLiteral).str_val() !in ['keep', 'skip'] {
				fa_why(492)
				return none
			}
			skip = (v as cx.ProgramLiteral).str_val() == 'skip'
		}
	}
	col := group_plain_column_name(c.args()[0]) or {
		fa_why(498)
		return none
	}
	j := p.names.index(col)
	if j < 0 {
		fa_why(502)
		return none
	}
	mut ci := fp.cols.index(j)
	if ci < 0 {
		ci = fp.cols.len
		fp.cols << j
	}
	return FaOut{
		name: name
		op:   .mean
		col:  ci
		skip: skip
	}
}

// fa_top_out answers `[?for-array [in $v $group/X] [order-by $v desc] [take N] [yield $v]]` (or
// asc) as a top output, or none.
fn fa_top_out(name string, f cx.ProgramForComp, p &FlPlan, mut fp FaPlan) ?FaOut {
	if f.outer_form != .array || f.yield_form != .sequence || f.path.len > 0 || f.clauses.len != 3 {
		fa_why(413)
		return none
	}
	if _ := f.yield_value {
		fa_why(416)
		return none
	}
	g := f.clauses[0]
	if g.kind != .generator || g.bind == '' || g.bind == '_' {
		fa_why(420)
		return none
	}
	if _ := g.pattern {
		fa_why(423)
		return none
	}
	if _ := g.expr {
		fa_why(426)
		return none
	}
	src := g.source or {
		fa_why(428)
		return none
	}
	col := group_plain_column_name(src) or {
		fa_why(429)
		return none
	}
	ob := f.clauses[1]
	if ob.kind != .order_by || ob.order_keys.len != 1 {
		fa_why(432)
		return none
	}
	if _ := ob.expr {
		fa_why(435)
		return none
	}
	ok := ob.order_keys[0]
	if !fa_is_bare(ok.expr, g.bind) || ok.direction !in ['', 'asc', 'desc'] {
		fa_why(439)
		return none
	}
	tk := f.clauses[2]
	if tk.kind != .take {
		fa_why(443)
		return none
	}
	te := tk.expr or {
		fa_why(445)
		return none
	}
	if te !is cx.ProgramLiteral {
		fa_why(447)
		return none
	}
	tl := te as cx.ProgramLiteral
	if tl.kind != .int_lit || tl.int_val() < 0 || tl.int_val() > 1000000 {
		fa_why(451)
		return none
	}
	if !fa_is_bare(f.yield, g.bind) {
		fa_why(454)
		return none
	}
	j := p.names.index(col)
	if j < 0 {
		fa_why(458)
		return none
	}
	mut ci := fp.cols.index(j)
	if ci < 0 {
		ci = fp.cols.len
		fp.cols << j
	}
	return FaOut{
		name: name
		op:   .top
		col:  ci
		take: int(tl.int_val())
		desc: ok.direction == 'desc'
	}
}

// fa_scalar_lit answers a scalar literal's value as eval_literal answers it (a text, an int, a float
// or a bool, with no path or type), or none.
fn fa_scalar_lit(e cx.ProgramNode) ?cx.Node {
	if e !is cx.ProgramLiteral {
		return none
	}
	l := e as cx.ProgramLiteral
	if l.path().len > 0 || l.data_type() != '' || l.attrs().len != 0 {
		return none
	}
	return match l.kind {
		.string_lit { scalar(cx.sv_of(l.str_val()), cx.ScalarType.string_type) }
		.int_lit { scalar(cx.sv_of(l.int_val()), cx.ScalarType.int_type) }
		.float_lit { scalar(cx.sv_of(l.flt_val()), cx.ScalarType.float_type) }
		.bool_lit { scalar(cx.sv_of(l.bool_val()), cx.ScalarType.bool_type) }
		else { none }
	}
}

// fa_is_bare answers whether `e` is the bare binding `$name`.
fn fa_is_bare(e cx.ProgramNode, name string) bool {
	if e !is cx.ProgramBinding {
		return false
	}
	b := e as cx.ProgramBinding
	return (b.name == name || b.name == '\$' + name) && b.path().len == 0 && b.type_test() == ''
		&& !b.is_rest()
}

// fa_out_int answers whether output oi is an int column (else a float one).
fn fa_out_int(fp &FaPlan, oi int) bool {
	o := fp.outs[oi]
	return match o.op {
		.count { true }
		.ndistinct { true }
		.sum, .max, .min { !fp.flt[o.col] }
		.arith { o.aop != `/` && fa_out_int(fp, o.a) && fa_out_int(fp, o.b) }
		.alias { fa_out_int(fp, o.a) }
		else { false }
	}
}

// fa_int_at / fa_flt_at read output oi's value for group gi (its kind as fa_out_int says).
@[inline]
fn fa_int_at(fp &FaPlan, g &FaGroups, answers []&FaAnswer, oi int, gi int) i64 {
	o := fp.outs[oi]
	if o.op == .alias {
		return fa_int_at(fp, g, answers, o.a, gi)
	}
	if o.op == .count {
		return i64(g.counts[gi])
	}
	if o.op == .sum && fp.isum[o.col] {
		return g.isum[gi * fp.cols.len + o.col]
	}
	return answers[oi].ints[gi]
}

@[inline]
fn fa_flt_at(fp &FaPlan, g &FaGroups, answers []&FaAnswer, oi int, gi int) f64 {
	if fa_out_int(fp, oi) {
		return f64(fa_int_at(fp, g, answers, oi, gi))
	}
	o := fp.outs[oi]
	if o.op == .alias {
		return fa_flt_at(fp, g, answers, o.a, gi)
	}
	return answers[oi].flts[gi]
}

// fa_nth_out answers `[$nth $key i]` as a key part read, or none.
fn fa_nth_out(name string, e cx.ProgramNode, p &FlPlan, env &MatchEnv) ?FaOut {
	if e !is cx.ProgramCall {
		fa_why(527)
		return none
	}
	c := e as cx.ProgramCall
	if (c.name != 'nth' && c.name != '\$nth') || c.args().len != 2 || c.path().len > 0 || c.fallible()
		|| c.must_succeed() || c.arg_labels().any(it != '') || fused_name_rebound('nth', env)
		|| p.key.len < 2 {
		fa_why(533)
		return none
	}
	a0 := c.args()[0]
	if a0 !is cx.ProgramBinding {
		fa_why(537)
		return none
	}
	b := a0 as cx.ProgramBinding
	if (b.name != 'key' && b.name != '\$key') || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		fa_why(541)
		return none
	}
	a1 := c.args()[1]
	if a1 !is cx.ProgramLiteral {
		fa_why(545)
		return none
	}
	il := a1 as cx.ProgramLiteral
	if il.kind != .int_lit || il.int_val() < 1 || il.int_val() > p.key.len {
		fa_why(549)
		return none
	}
	return FaOut{
		name: name
		op:   .nth
		part: int(il.int_val()) - 1
	}
}

// ── the scan ────────────────────────────────────────────────────────────────────────────────

// FaTable is an open-addressed hash of key code vectors (k codes a group) to local group ids.
struct FaTable {
mut:
	k     int
	mask  int
	slots []int // group id + 1; 0 empty
	codes []i64 // group g's codes at g*k .. g*k+k
	n     int
	grows int // the times the slots were re-made larger
	// https://github.com/cx-home/cx-core-code/issues/339 S3 (probe): a one-code key (k == 1: one int,
	// a packed tuple, a dictionary index) keeps its code in the slot beside the group id (ws; slots
	// unused) — a probe reads one 16-byte slot, not a slot and then the group's code in `codes`
	wide bool
	ws   []FaSlot
}

// FaSlot is a wide slot (FaTable.wide): a group's one code beside its id + 1 (0: empty).
struct FaSlot {
	code i64
	g    int
}

// https://github.com/cx-home/cx-core-code/issues/339 S3 (probe) — g_fa_probe_wide: the group tables made
// with wide slots; g_fa_scan_sized: the hashed fa_scan passes whose table was reserved once from the rate
// their first fa_size_probe hashed rows opened groups at (over the range's rows); g_fa_scan_late_grows:
// the slot re-makes of a hashed fa_scan pass's table after those rows; g_fa_probe_pf_chunks: the chunks
// whose codes were hashed first and probed with a later row's slot prefetched (S3b). g_fa_probe_off (a
// test's) and CX_FA_PROBE=0: none of S3 (k codes a slot's group, no sizing, no prefetch);
// g_fa_probe_pf_off and CX_FA_PROBE_PF=0: S3 without S3b's prefetch.
__global g_fa_probe_wide = u64(0)
__global g_fa_scan_sized = u64(0)
__global g_fa_scan_late_grows = u64(0)
__global g_fa_probe_pf_chunks = u64(0)
__global g_fa_probe_off = false
__global g_fa_probe_pf_off = false

const fa_probe_env_off = os.getenv('CX_FA_PROBE') == '0'
const fa_probe_pf_env_off = os.getenv('CX_FA_PROBE_PF') == '0'

// fa_pf_dist: the rows ahead of the probed row whose slot S3b prefetches
const fa_pf_dist = 16

// the slot prefetch of S3b (cx_fa_probe.c; no-op under tcc)
#include "cx_fa_probe.c"

fn C.cx_fa_prefetch(p voidptr)

fn fa_table(k int) FaTable {
	return fa_table_w(k, true)
}

// fa_route_table is the group table of fa_scan's parts and their merge (cx-core-code#339 S2-fix (c)):
// wide slots only on the hashed route — a packed key of at most fa_pack_span codes finds a row's
// group at its code (pmap / gmap), and its table, read only for a new group's code and in the merge,
// keeps the narrow slots it has with CX_FA_PROBE=0 (g2: 10,000 codes)
fn fa_route_table(fp &FaPlan) FaTable {
	return fa_table_w(fp.kk(), !(fp.pack && (i64(1) << u32(fp.pbits)) <= fa_pack_span))
}

fn fa_table_w(k int, wide_ok bool) FaTable {
	if wide_ok && k == 1 && !fa_probe_env_off && !g_fa_probe_off {
		stdatomic.add_u64(&g_fa_probe_wide, 1)
		return FaTable{
			k:    1
			mask: 1023
			wide: true
			ws:   []FaSlot{len: 1024}
		}
	}
	return FaTable{
		k:     k
		mask:  1023
		slots: []int{len: 1024}
	}
}

// fa_hash1 is fa_hash of one code (k == 1).
@[inline]
fn fa_hash1(x i64) u64 {
	mut h := (u64(0x9E3779B97F4A7C15) ^ u64(x)) * 0xBF58476D1CE4E5B9
	h ^= h >> 31
	return h
}

// slot_data answers the slots' buffer (fa_scan_ptrs).
fn (t &FaTable) slot_data() voidptr {
	if t.wide {
		return t.ws.data
	}
	return t.slots.data
}

// prefetch asks for the wide slot a code of hash h probes first (S3b).
@[inline]
fn (t &FaTable) prefetch(h u64) {
	pw := unsafe { &FaSlot(t.ws.data) }
	C.cx_fa_prefetch(unsafe { voidptr(&pw[int(h & u64(t.mask))]) })
}

// find1 answers the group of one code x of hash h (fa_hash1) in a wide table, adding it (true) when
// it is new: the probe compares the slot's own code.
@[inline]
fn (mut t FaTable) find1(x i64, h u64) (int, bool) {
	pw := unsafe { &FaSlot(t.ws.data) }
	mut s := int(h & u64(t.mask))
	for {
		sl := unsafe { &pw[s] }
		if sl.g == 0 {
			break
		}
		if sl.code == x {
			return sl.g - 1, false
		}
		s = (s + 1) & t.mask
	}
	g := t.n
	t.n++
	t.codes << x
	unsafe {
		pw[s] = FaSlot{
			code: x
			g:    g + 1
		}
	}
	if t.n * 2 > t.mask {
		t.grow()
	}
	return g, true
}

@[inline]
fn fa_hash(c []i64, at int, k int) u64 {
	pc := unsafe { &i64(c.data) }
	mut h := u64(0x9E3779B97F4A7C15)
	for x in 0 .. k {
		h = (h ^ u64(unsafe { pc[at + x] })) * 0xBF58476D1CE4E5B9
		h ^= h >> 31
	}
	return h
}

// find answers the group of the codes `c[at..at+k]`, adding it (true) when it is new. The probe
// reads the slots and the codes through their buffers (no bounds check or copy per read).
fn (mut t FaTable) find(c []i64, at int) (int, bool) {
	if t.wide {
		x := unsafe { (&i64(c.data))[at] }
		return t.find1(x, fa_hash1(x))
	}
	k := t.k
	pc := unsafe { &i64(c.data) }
	ps := unsafe { &int(t.slots.data) }
	pt := unsafe { &i64(t.codes.data) }
	mut s := int(fa_hash(c, at, k) & u64(t.mask))
	for {
		g1 := unsafe { ps[s] }
		if g1 == 0 {
			break
		}
		g := g1 - 1
		mut same := true
		for x in 0 .. k {
			if unsafe { pt[g * k + x] != pc[at + x] } {
				same = false
				break
			}
		}
		if same {
			return g, false
		}
		s = (s + 1) & t.mask
	}
	g := t.n
	t.n++
	// the new group's codes, written into the grown buffer (no push per code)
	n0 := t.codes.len
	unsafe {
		t.codes.grow_len(k)
	}
	pn := unsafe { &i64(t.codes.data) }
	for x in 0 .. k {
		unsafe {
			pn[n0 + x] = pc[at + x]
		}
	}
	unsafe {
		ps[s] = g + 1
	}
	if t.n * 2 > t.mask {
		t.grow()
	}
	return g, true
}

fn (mut t FaTable) grow() {
	g_fa_table_grows++
	t.remake((t.mask + 1) * 2 - 1)
}

// reserve sizes the table once for `n` groups: the slots re-made at the size n groups would grow
// them to (at most half full) and room for n groups' codes, so no group after it re-makes them.
fn (mut t FaTable) reserve(n int) {
	mut nm := t.mask
	for n * 2 > nm {
		nm = nm * 2 + 1
	}
	if nm > t.mask {
		t.remake(nm)
	}
	t.codes.ensure_cap(n * t.k)
}

// remake re-slots the groups into a table of nm + 1 slots (nm + 1 a power of two).
fn (mut t FaTable) remake(nm int) {
	if t.wide {
		mut nw := []FaSlot{len: nm + 1}
		pw := unsafe { &FaSlot(nw.data) }
		pc := unsafe { &i64(t.codes.data) }
		for g in 0 .. t.n {
			x := unsafe { pc[g] }
			mut s := int(fa_hash1(x) & u64(nm))
			for unsafe { pw[s].g } != 0 {
				s = (s + 1) & nm
			}
			unsafe {
				pw[s] = FaSlot{
					code: x
					g:    g + 1
				}
			}
		}
		t.ws = nw
		t.mask = nm
		t.grows++
		return
	}
	mut ns := []int{len: nm + 1}
	pn := unsafe { &int(ns.data) }
	for g in 0 .. t.n {
		mut s := int(fa_hash(t.codes, g * t.k, t.k) & u64(nm))
		for unsafe { pn[s] } != 0 {
			s = (s + 1) & nm
		}
		unsafe {
			pn[s] = g + 1
		}
	}
	t.slots = ns
	t.mask = nm
	t.grows++
}

// fa_int_span: the most values a one-part int key's slot map spans (fa_scan; 512 KB a worker)
// with the wider span off (fa_direct_span)
const fa_int_span = 65536

// https://github.com/cx-home/cx-core-code/issues/339 S4 (H2O g5 / g8: sums and the top two of v3 by id6, 100,000
// values over 10 M rows): a one-part int key's slot map spans at most max(fa_direct_floor, rows / 16)
// values, capped at fa_direct_cap (2^21 ints, 16 MB) — at most half an int a row of the scan — so a
// key of more than 65,536 values in a long scan finds a row's group at its value, not by hash
// (fa_int_chunks_span, fa_seg_claim_new, FaIntMap.widen). rows: the scan's (fa_scan's nrows; a
// claim's: the list's).
const fa_direct_floor = 65536
const fa_direct_cap = 1 << 21

// fa_direct_env_off (CX_FA_DIRECT=0) and g_fa_direct_off (a test's): the span limit stays
// fa_int_span, as before. g_fa_direct_floor (a test's; 0: fa_direct_floor) lowers the floor so a
// small list can read the rows / 16 rule. g_fa_direct_wide: the scans whose int key's slot map
// spans more values than the floor (fused_agg_direct_test.v).
const fa_direct_env_off = os.getenv('CX_FA_DIRECT') == '0'

__global g_fa_direct_off = false
__global g_fa_direct_floor = 0
__global g_fa_direct_wide = u64(0)

// fa_direct_floor_now answers the floor of fa_direct_span: g_fa_direct_floor when a test set it,
// else fa_direct_floor; fa_int_span with the switch off (no span is past it then).
fn fa_direct_floor_now() int {
	if fa_direct_env_off || g_fa_direct_off {
		return fa_int_span
	}
	return if g_fa_direct_floor > 0 { g_fa_direct_floor } else { fa_direct_floor }
}

// fa_direct_span answers the most values a one-part int key's slot map spans in a scan of `rows`
// rows: max(fa_direct_floor, rows / 16) capped at fa_direct_cap; fa_int_span with the switch off.
fn fa_direct_span(rows int) int {
	if fa_direct_env_off || g_fa_direct_off {
		return fa_int_span
	}
	floor := fa_direct_floor_now()
	mut s := rows / 16
	if s < floor {
		s = floor
	}
	if s > fa_direct_cap {
		s = fa_direct_cap
	}
	return s
}

// fa_size_probe: the rows of a partition after which its group table's size is read from the groups it
// opened so far (fa_part_fold)
const fa_size_probe = 4096

// fa_pack_span: a packed tuple key whose codes number at most this many finds a row's group at
// its code (fa_scan and the merge of fa_range_groups; 256 KB a worker), as a narrow int key does
// at its value
const fa_pack_span = 65536

// FaIntMap is a narrow int key's slot map: the group at each value less `base` (-1: none yet).
struct FaIntMap {
mut:
	m    []int
	base i64
	lim  int // the most values it spans (fa_direct_span); 0: fa_int_span
}

// widen widens the map to the values of int column `c` (rows rows) and answers true, or answers
// false when they would span more than its limit (lim; 0: fa_int_span).
fn (mut im FaIntMap) widen(c &cx.Column, rows int) bool {
	if rows == 0 {
		return true
	}
	mut mn := c.int_value(0)
	mut mx := mn
	for i in 1 .. rows {
		v := c.int_value(i)
		if v < mn {
			mn = v
		}
		if v > mx {
			mx = v
		}
	}
	if im.m.len > 0 {
		if im.base < mn {
			mn = im.base
		}
		top := im.base + i64(im.m.len) - 1
		if top > mx {
			mx = top
		}
	}
	// the span in u64, so values far apart cannot overflow it
	lim := if im.lim > 0 { im.lim } else { fa_int_span }
	if u64(mx) - u64(mn) >= u64(lim) {
		return false
	}
	n := int(mx - mn) + 1
	if im.m.len == 0 || mn != im.base || n != im.m.len {
		mut nm := []int{len: n, init: -1}
		for x, g in im.m {
			nm[int(im.base - mn) + x] = g
		}
		im.m = nm
		im.base = mn
		stdatomic.add_u64(&g_fa_int_widens, 1)
	}
	return true
}

// FaPart is one worker's chunk range: its groups in first-appearance order, each row's group, and
// the folded int sums.
struct FaPart {
mut:
	bail   bool
	iidx   bool // a narrow int key found some chunk's groups by value (fa_int_index)
	tab    FaTable
	first  []int
	counts []int
	gid    []int // per row of the range: its local group (when a column is laid out)
	// the segment route (fa_seg_ok): the range's laid-out float cells chunk by chunk — a chunk's
	// block (its rows * the laid-out columns, from its first row's place in the range * those
	// columns) holds each laid-out column's cells of its rows, a column after another, ordered by
	// local group (in row order within one); sego holds each chunk's local groups' offsets in a
	// column's part of its block (segng[c] + 1 of them, from segs0[c]: the last is its rows)
	segbuf []f64
	sego   []int
	segs0  []int
	segng  []int
	// per (local group, read column): an int sum's total and its prefixes' extremes, and the
	// count of the cells it read (a column with null cells skips them)
	sum  []i64
	pmax []i64
	pmin []i64
	nn   []int
	// per read column of fp.fsc (https://github.com/cx-home/cx-core-code/issues/339 S5): its [$sum]
	// per local group in SUM-270's blocks (fsum), and the left fold from 0.0 a [$math:mean] divides
	// (fmean), each row's cell added in row order as the scan finds its group; at least the
	// groups long (fa_fsum_room)
	fsum  []FBlockSums
	fmean [][]f64
	// a run pass's arrays above and gid carved from one paged block (fa_run_pages); unmapped by
	// fa_range_groups when the pass is done
	scr FaScratch
	// slice 4c (seg_claim): the order this worker claimed its chunks in — 0 one chunk or none, 1
	// ascending, -1 descending, 2 both (fa_range_groups bounds the int sums' prefixes by it)
	cdir int
	// cx-core-code#339 T1: the top-N runs by local group the scan keeps (fp.tops)
	topr []FaTopRun
}

// fa_codes writes chunk `ch`'s key codes, k per row, into `codes` (at least the chunk's rows * k
// long); the chunk's first row is row0.
fn fa_codes(ch &cx.Chunk, fp &FaPlan, row0 int, mut codes []i64) {
	if fp.pack {
		fa_pack_codes(ch, fp, row0, mut codes)
		return
	}
	k := fp.parts.len
	rows := ch.rows
	pc := unsafe { &i64(codes.data) }
	for x, f in fp.parts {
		if fp.ktext[x] {
			tc := unsafe { &u32(fp.tcodes[x].data) }
			for i in 0 .. rows {
				unsafe {
					pc[i * k + x] = i64(tc[row0 + i])
				}
			}
			continue
		}
		c := ch.col(f)
		if fp.kdict[x] {
			for i in 0 .. rows {
				unsafe {
					pc[i * k + x] = i64(c.dict_index(i))
				}
			}
		} else {
			for i in 0 .. rows {
				unsafe {
					pc[i * k + x] = c.int_value(i)
				}
			}
		}
	}
}

// fa_text_cols answers text field `f`'s column in every chunk and, for a dictionary chunk, its
// dictionary (else nil): a row's string is then two loads away.
fn fa_text_cols(l &cx.ShapedRecordList, f int) ([]&cx.Column, []&cx.Column) {
	mut cols := []&cx.Column{cap: l.chunks.len}
	mut dicts := []&cx.Column{cap: l.chunks.len}
	for ch in l.chunks {
		c := ch.col(f)
		cols << c
		dicts << if c.kind() == .dict {
			c.dictionary() or { panic('fa_text_cols: a dict column without its dictionary') }
		} else {
			unsafe { &cx.Column(nil) }
		}
	}
	return cols, dicts
}

// fa_text is row i's string of a chunk's text column `c` (its dictionary `d`, or nil); the run
// route's partition walk reads its strings with it (fa_irun_fold).
@[inline]
fn fa_text(c &cx.Column, d &cx.Column, i int) string {
	if !isnil(d) {
		return d.text_at(c.dict_index(i))
	}
	return c.text_at(i)
}

// fa_slot spreads a string hash over a partition table's slots (Fibonacci hashing: the
// product's high bits, which every bit of the hash reaches)
@[inline]
fn fa_slot(h u32) u32 {
	return u32((u64(h) * u64(0x9E3779B97F4A7C15)) >> 32)
}

// fa_str_hash is a string's 32-bit hash: its partition is the hash mod the worker count.
@[inline]
fn fa_str_hash(s string) u32 {
	return u32(hash.wyhash_c(s.str, u64(s.len), 0) >> 32)
}

// fa_intern_range gives the rows of chunks [c_lo, c_hi) of a text key part (one worker, the whole
// list) codes in first-appearance order, written at codes[row].
fn fa_intern_range(cols []&cx.Column, dicts []&cx.Column, starts []int, c_lo int, c_hi int, codes &u32) {
	mut m := map[string]u32{}
	for chi in c_lo .. c_hi {
		c := cols[chi]
		d := dicts[chi]
		row := starts[chi]
		rows := starts[chi + 1] - row
		if !isnil(d) {
			// a dictionary chunk: each index's string is looked up once
			mut dm := []i64{len: d.len(), init: -1}
			for i in 0 .. rows {
				ix := c.dict_index(i)
				mut lc := dm[ix]
				if lc < 0 {
					s := d.text_at(ix)
					lc = i64(m[s] or {
						n := u32(m.len)
						m[s] = n
						n
					})
					dm[ix] = lc
				}
				unsafe {
					codes[row + i] = u32(lc)
				}
			}
		} else {
			for i in 0 .. rows {
				s := c.text_at(i)
				lc := m[s] or {
					n := u32(m.len)
					m[s] = n
					n
				}
				unsafe {
					codes[row + i] = lc
				}
			}
		}
	}
}

// fa_intern_hash writes the hash of every row of chunks [c_lo, c_hi) of a text key part at
// hrow[row] (a dictionary chunk hashes each index's string once) and answers the count of the
// range's rows in each of the np partitions.
fn fa_intern_hash(cols []&cx.Column, dicts []&cx.Column, starts []int, c_lo int, c_hi int, np int, hrow &u32) []int {
	mut cnt := []int{len: np}
	pc := unsafe { &int(cnt.data) }
	unp := u32(np)
	for chi in c_lo .. c_hi {
		c := cols[chi]
		d := dicts[chi]
		row := starts[chi]
		rows := starts[chi + 1] - row
		if !isnil(d) {
			mut dh := []i64{len: d.len(), init: -1}
			pd := unsafe { &i64(dh.data) }
			for i in 0 .. rows {
				ix := c.dict_index(i)
				mut h := unsafe { pd[ix] }
				if h < 0 {
					h = i64(fa_str_hash(d.text_at(ix)))
					unsafe {
						pd[ix] = h
					}
				}
				unsafe {
					hrow[row + i] = u32(h)
					pc[u32(h) % unp]++
				}
			}
		} else {
			// a plain utf8 chunk: each string hashed at its offsets in the chunk's bytes (no
			// string built per row)
			po := unsafe { &i32(c.values_ptr()) }
			pb := unsafe { &u8(c.bytes_ptr()) }
			for i in 0 .. rows {
				a := unsafe { po[i] }
				h := u32(hash.wyhash_c(unsafe { pb + a }, u64(unsafe { po[i + 1] } - a), 0) >> 32)
				unsafe {
					hrow[row + i] = h
					pc[h % unp]++
				}
			}
			C.atomic_fetch_add_u64(voidptr(&g_fa_intern_offset_reads), u64(rows))
		}
	}
	return cnt
}

// fa_intern_list writes the rows of chunks [c_lo, c_hi) into their partitions' lists, at each
// partition's next slot (start[p]), in row order: an entry is the row's chunk << 16 | its row in
// the chunk (a chunk holds at most chunk_rows_max = 65,536 rows).
fn fa_intern_list(starts []int, c_lo int, c_hi int, np int, start []int, hrow &u32, idx &u32) {
	mut cur := start.clone()
	pc := unsafe { &int(cur.data) }
	unp := u32(np)
	for chi in c_lo .. c_hi {
		row := starts[chi]
		rows := starts[chi + 1] - row
		e0 := u32(chi) << 16
		for i in 0 .. rows {
			pp := unsafe { hrow[row + i] } % unp
			unsafe {
				idx[pc[pp]] = e0 | u32(i)
				pc[pp]++
			}
		}
	}
}

// fa_intern_part codes partition p of np, whose rows (in row order) are idx[lo .. hi): its
// distinct strings take local codes 0, 1, ... in first-appearance order, and a row's code is its
// string's local code * np + p, so equal strings (one hash, one partition) share a code and two
// partitions' codes never meet. The table holds each code's hash and a copy of its string's bytes
// in the partition's own buffer, so a probe compares against bytes the worker just wrote rather
// than a first row's string elsewhere in the column.
fn fa_intern_part(cols []&cx.Column, dicts []&cx.Column, starts []int, idx &u32, lo int, hi int, hrow &u32, p int, np int, codes &u32) {
	// a slot holds a stored string's hash (high half) and its code + 1 (low half; 0 = empty), so a
	// probe compares hashes without leaving the table, and the table grows from its own slots
	mut mask := u32(1023)
	mut slots := []u64{len: 1024}
	mut ps := unsafe { &u64(slots.data) }
	mut n := u32(0)
	mut offs := []int{len: 1}
	mut bytes := []u8{cap: 4096}
	up := u32(np)
	pp := u32(p)
	mut lch := -1
	mut cpo := unsafe { &i32(nil) }
	mut cpb := unsafe { &u8(nil) }
	mut cc := unsafe { &cx.Column(nil) }
	mut cd := unsafe { &cx.Column(nil) }
	mut nr := u64(0)
	defer {
		C.atomic_fetch_add_u64(voidptr(&g_fa_intern_offset_reads), nr)
	}
	for j in lo .. hi {
		e := unsafe { idx[j] }
		chi := int(e >> 16)
		i := int(e & 0xffff)
		row := starts[chi] + i
		h := unsafe { hrow[row] }
		if chi != lch {
			lch = chi
			cc = cols[chi]
			cd = dicts[chi]
			if isnil(cd) {
				cpo = unsafe { &i32(cc.values_ptr()) }
				cpb = unsafe { &u8(cc.bytes_ptr()) }
			}
		}
		// the row's string: a plain utf8 chunk's at its offsets in the chunk's bytes, a dictionary
		// chunk's entry
		mut sp := unsafe { &u8(nil) }
		mut sn := 0
		if isnil(cd) {
			a := unsafe { cpo[i] }
			sn = int(unsafe { cpo[i + 1] } - a)
			sp = unsafe { cpb + a }
			nr++
		} else {
			s := cd.text_at(cc.dict_index(i))
			sp = s.str
			sn = s.len
		}
		mut sl := fa_slot(h) & mask
		mut sc := u32(0)
		for {
			v := unsafe { ps[sl] }
			if v == 0 {
				sc = n
				n++
				if sn > 0 {
					unsafe { bytes.push_many(sp, sn) }
				}
				offs << bytes.len
				unsafe {
					ps[sl] = (u64(h) << 32) | u64(sc + 1)
				}
				if n * 2 > mask {
					// grow: every slot moves to its place in a table twice the size
					old := slots
					om := mask
					mask = mask * 2 + 1
					slots = []u64{len: int(mask) + 1}
					ps = unsafe { &u64(slots.data) }
					po := unsafe { &u64(old.data) }
					for x in 0 .. int(om) + 1 {
						ov := unsafe { po[x] }
						if ov == 0 {
							continue
						}
						mut t := fa_slot(u32(ov >> 32)) & mask
						for unsafe { ps[t] } != 0 {
							t = (t + 1) & mask
						}
						unsafe {
							ps[t] = ov
						}
					}
				}
				break
			}
			if u32(v >> 32) == h {
				c := int(u32(v) - 1)
				po := unsafe { &int(offs.data) }
				a := unsafe { po[c] }
				m := unsafe { po[c + 1] } - a
				if m == sn && (m == 0 || unsafe { vmemcmp(&u8(bytes.data) + a, sp, m) } == 0) {
					sc = u32(c)
					break
				}
			}
			sl = (sl + 1) & mask
		}
		unsafe {
			codes[row] = sc * up + pp
		}
	}
}

// fa_intern codes every interned text key part's rows (columnar.md §5.3). On w workers each
// hashes its chunk range's strings and lists its rows by partition (the hash mod w); each
// partition then belongs to one worker, which gives the partition's distinct strings codes in row
// order (fa_intern_part). Equal strings get equal codes and different strings different ones, so
// the groups are the walker's; a code never reaches the answer (a key reads its group's first row).
// A one-part text key of many groups on more than one worker takes fa_intern_runs instead.
fn fa_intern(l &cx.ShapedRecordList, mut fp FaPlan, t int) {
	nch := l.chunks.len
	n := l.starts[nch]
	for x in 0 .. fp.parts.len {
		if !fp.ktext[x] || n == 0 {
			continue
		}
		cols, dicts := fa_text_cols(l, fp.parts[x])
		mut codes := []u32{len: n}
		cp := unsafe { &u32(codes.data) }
		w := if t < 1 {
			1
		} else if t > nch {
			nch
		} else {
			t
		}
		if fa_phases {
			mut nd := 0
			mut tot := 0
			for chi in 0 .. nch {
				if !isnil(dicts[chi]) {
					nd++
					tot += dicts[chi].len()
				}
			}
			eprintln('FA-INTERN part=${x} of ${fp.parts.len} dict-chunks=${nd} of ${nch} dict-entries=${tot} rows=${n} kdict=${fp.kdict} ktext=${fp.ktext}')
		}
		// the partitions' codes (local code * w + w - 1) must fit a u32; else one worker codes all
		if w == 1 || u64(n) * u64(w) >= u64(max_u32) {
			fa_intern_range(cols, dicts, l.starts, 0, nch, cp)
			fp.tcodes[x] = codes
			continue
		}
		mut hrow := []u32{len: n}
		hp := unsafe { &u32(hrow.data) }
		mut cnts := [][]int{len: w}
		fw_run_part(w, fn [cols, dicts, l, nch, w, hp, mut cnts] (i int) {
			cnts[i] = fa_intern_hash(cols, dicts, l.starts, nch * i / w, nch * (i + 1) / w, w, hp)
		})
		// partition p's rows: range 0's, then range 1's, ... — in row order
		mut starts := [][]int{cap: w}
		for _ in 0 .. w {
			starts << []int{len: w}
		}
		mut pstart := []int{len: w + 1}
		mut at := 0
		for p in 0 .. w {
			pstart[p] = at
			for i in 0 .. w {
				starts[i][p] = at
				at += cnts[i][p]
			}
		}
		pstart[w] = at
		mut idx := []u32{len: n}
		ip := unsafe { &u32(idx.data) }
		fw_run_part(w, fn [l, nch, w, starts, hp, ip] (i int) {
			fa_intern_list(l.starts, nch * i / w, nch * (i + 1) / w, w, starts[i], hp, ip)
		})
		fw_run_part(w, fn [cols, dicts, l, ip, pstart, hp, w, cp] (p int) {
			fa_intern_part(cols, dicts, l.starts, ip, pstart[p], pstart[p + 1], hp, p, w, cp)
		})
		g_fa_intern_part_runs++
		if fp.parts.len == 1 {
			// one text key: its partitions are the groups' partitions (fa_part_groups)
			fp.ipart_ent = idx
			fp.ipart_off = pstart
			fp.ipart_np = w
		}
		fp.tcodes[x] = codes
	}
}

// fa_text_many answers whether the first chunk of text key part 0 alone holds more than `lim`
// distinct strings (by their hashes: a collision undercounts by one, which no decision minds).
fn fa_text_many(l &cx.ShapedRecordList, fp &FaPlan, lim int) bool {
	c := l.chunks[0].col(fp.parts[0])
	rows := l.chunks[0].rows
	if c.kind() == .dict {
		d := c.dictionary() or { return false }
		return d.len() > lim
	}
	mut mask := u32(1)
	for mask < u32(rows) * 2 {
		mask = mask * 2 + 1
	}
	mut slots := []u32{len: int(mask) + 1}
	ps := unsafe { &u32(slots.data) }
	mut n := 0
	for i in 0 .. rows {
		h := fa_str_hash(c.text_at(i))
		mut sl := fa_slot(h) & mask
		for {
			v := unsafe { ps[sl] }
			if v == h + 1 {
				break
			}
			if v == 0 {
				unsafe {
					ps[sl] = h + 1
				}
				n++
				if n > lim {
					return true
				}
				break
			}
			sl = (sl + 1) & mask
		}
	}
	return false
}

// fa_irun_count answers the count of the rows of chunks [c_lo, c_hi) of a text key part in each
// of the np partitions (a row's partition is its string's hash mod np; a dictionary chunk hashes
// each index's string once). Nothing is written per row: the list pass hashes the rows again.
fn fa_irun_count(cols []&cx.Column, dicts []&cx.Column, starts []int, c_lo int, c_hi int, np int) []int {
	mut cnt := []int{len: np}
	pc := unsafe { &int(cnt.data) }
	unp := u32(np)
	for chi in c_lo .. c_hi {
		c := cols[chi]
		d := dicts[chi]
		rows := starts[chi + 1] - starts[chi]
		if !isnil(d) {
			mut dh := []i64{len: d.len(), init: -1}
			pd := unsafe { &i64(dh.data) }
			for i in 0 .. rows {
				ix := c.dict_index(i)
				mut h := unsafe { pd[ix] }
				if h < 0 {
					h = i64(fa_str_hash(d.text_at(ix)))
					unsafe {
						pd[ix] = h
					}
				}
				unsafe {
					pc[u32(h) % unp]++
				}
			}
		} else {
			for i in 0 .. rows {
				unsafe {
					pc[fa_str_hash(c.text_at(i)) % unp]++
				}
			}
		}
	}
	return cnt
}

// FaIrunBlk — what a one-pass list (fa_irun_list through blocks) leaves: the partition of each
// block it took, in the order it took them (block k's entries start at its range's base + k *
// fa_irun_block), and each partition's next slot (the end of its last block's entries).
struct FaIrunBlk {
mut:
	parts []int
	cur   []int
}

// fa_irun_list writes the rows of chunks [c_lo, c_hi) into their partitions' runs, at each
// partition's next slot (start[p]), in row order: the row's entry (its chunk << 16 | its row in the
// chunk) and hash, then each read column's cells — a chunk's rows read in order, column by column,
// each written at the slot the row took (one write stream per partition and column).
// https://github.com/cx-home/cx-core-code/issues/270 (design slice 6, fa_irun_blocks): with `bsz` > 0
// there is no count pass before it — a partition's slots are blocks of bsz entries taken in turn
// from the range's own region at `base` (a row whose partition's block is full takes the next), so
// each row's partition (its hash or code) is computed once; the blocks taken come back in order.
fn fa_irun_list(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, cols []&cx.Column, dicts []&cx.Column, c_lo int, c_hi int, np int, start []int, base int, bsz int) FaIrunBlk {
	mut cur := start.clone()
	pc := unsafe { &int(cur.data) }
	// a partition's block end: a counted list never reaches it
	mut lim := []int{len: np, init: if bsz > 0 { 0 } else { max_int }}
	pe := unsafe { &int(lim.data) }
	mut nb := base
	mut bparts := []int{}
	unp := u32(np)
	nc := fp.cols.len
	ent := unsafe { &u32(fp.irun_ent.data) }
	hsh := unsafe { &u32(fp.irun_hash.data) }
	// the slot each row of the chunk took (cx-core-code#309 piece 76: every row's slot and packed
	// code is written before it is read, so neither buffer is zero-filled)
	// a selection's kept rows (fused_sel_agg.v, P22): the two from the statement's arena when the
	// route may carve there (fa_sel_tmp_un)
	kept := !isnil(fp.sel_kept) && !fa_unfilled_off
	mut at := if kept {
		fa_sel_tmp_un[int](cx.chunk_rows_max)
	} else if fa_unfilled_off {
		[]int{len: cx.chunk_rows_max}
	} else {
		fa_unfilled[int](cx.chunk_rows_max)
	}
	pat := unsafe { &int(at.data) }
	mut codes := []i64{}
	if fp.pack {
		codes = if kept {
			fa_sel_tmp_un[i64](cx.chunk_rows_max)
		} else if fa_unfilled_off {
			[]i64{len: cx.chunk_rows_max}
		} else {
			fa_unfilled[i64](cx.chunk_rows_max)
		}
	}
	if !fa_unfilled_off {
		stdatomic.add_u64(&g_fa_irun_unfilled, 1)
	}
	pcode := unsafe { &i64(codes.data) }
	pcd := unsafe { &i64(fp.irun_code.data) }
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		nilc := unsafe { &cx.Column(nil) }
		c := if fp.pack { nilc } else { cols[chi] }
		d := if fp.pack { nilc } else { dicts[chi] }
		rows := ch.rows
		e0 := u32(chi) << 16
		if !isnil(fp.sel_kept) {
			// a selection's kept rows (fused_sel_agg.v): their codes and cells alone
			fa_irun_list_kept(ch, p, fp, chi, l.starts[chi], np, pc, pat, mut codes)
			continue
		}
		if fp.pack {
			// a packed tuple key: the code and its hash carried in the run (fused_agg_pack.v)
			fa_pack_codes(ch, fp, l.starts[chi], mut codes)
			for i in 0 .. rows {
				pk := unsafe { pcode[i] }
				h := fa_code_hash(pk)
				pp := h % unp
				unsafe {
					mut j := pc[pp]
					if j == pe[pp] {
						j = nb
						nb += bsz
						pe[pp] = nb
						bparts << int(pp)
					}
					pc[pp] = j + 1
					pat[i] = j
					ent[j] = e0 | u32(i)
					hsh[j] = h
					pcd[j] = pk
				}
			}
		} else if !isnil(d) {
			mut dh := []i64{len: d.len(), init: -1}
			pd := unsafe { &i64(dh.data) }
			for i in 0 .. rows {
				ix := c.dict_index(i)
				mut h := unsafe { pd[ix] }
				if h < 0 {
					h = i64(fa_str_hash(d.text_at(ix)))
					unsafe {
						pd[ix] = h
					}
				}
				pp := u32(h) % unp
				unsafe {
					mut j := pc[pp]
					if j == pe[pp] {
						j = nb
						nb += bsz
						pe[pp] = nb
						bparts << int(pp)
					}
					pc[pp] = j + 1
					pat[i] = j
					ent[j] = e0 | u32(i)
					hsh[j] = u32(h)
				}
			}
		} else {
			for i in 0 .. rows {
				h := fa_str_hash(c.text_at(i))
				pp := h % unp
				unsafe {
					mut j := pc[pp]
					if j == pe[pp] {
						j = nb
						nb += bsz
						pe[pp] = nb
						bparts << int(pp)
					}
					pc[pp] = j + 1
					pat[i] = j
					ent[j] = e0 | u32(i)
					hsh[j] = h
				}
			}
		}
		for ci in 0 .. nc {
			rc := ch.col(p.exprs[fp.cols[ci]].field)
			if fp.flt[ci] {
				pf := unsafe { &f64(fp.irun_f[ci].data) }
				for i in 0 .. rows {
					unsafe {
						pf[pat[i]] = rc.float_value(i)
					}
				}
			} else {
				pi := unsafe { &i64(fp.irun_i[ci].data) }
				for i in 0 .. rows {
					unsafe {
						pi[pat[i]] = rc.int_value(i)
					}
				}
			}
			if fp.nul[ci] {
				pok := unsafe { &bool(fp.irun_ok[ci].data) }
				for i in 0 .. rows {
					unsafe {
						pok[pat[i]] = rc.valid_at(i)
					}
				}
			}
		}
	}
	return FaIrunBlk{
		parts: bparts
		cur:   cur
	}
}

// fa_unfilled answers an array of n slots that are not zero-filled, for a pass that writes every
// slot before it reads one (a fill of a row-order array is a pass over it on the calling thread).
// A big one's pages are mapped in pieces before its first write (cx-core-code#309 piece 138,
// fa_heap_pieces): the workers that fill it fault its pages side by side.
fn fa_unfilled[T](n int) []T {
	a, _ := fa_unfilled_ask[T](n)
	return a
}

// fa_unfilled_ask is fa_unfilled, also answering whether the system was asked which of the
// array's pages are resident (fa_heap_warm; fa_scan counts its own asks)
fn fa_unfilled_ask[T](n int) ([]T, bool) {
	mut a := []T{cap: n}
	unsafe {
		a.grow_len(n)
	}
	mut asked := false
	if n > 0 {
		asked = fa_heap_pieces_ask(a.data, usize(n) * sizeof(T))
	}
	return a, asked
}

// fa_scan_ptrs answers the buffers of the arrays fa_scan's chunk loop may make or grow: a buffer
// that differs between two chunks was allocated in the pass (g_fa_scan_pass_allocs)
fn fa_scan_ptrs(pt &FaPart, segcnt []int, dmap []int, imap []int, pmap []int) [15]voidptr {
	return [pt.first.data, pt.counts.data, pt.sum.data, pt.pmax.data, pt.pmin.data, pt.nn.data,
		pt.tab.codes.data, pt.tab.slot_data(), pt.sego.data, pt.segs0.data, pt.segng.data, segcnt.data,
		dmap.data, imap.data, pmap.data]!
}

fn fa_ptrs_moved(a [15]voidptr, b [15]voidptr) u64 {
	mut n := u64(0)
	for i in 0 .. 15 {
		if a[i] != b[i] {
			n++
		}
	}
	return n
}

// FaScratch — a pass's paged scratch arrays (fa_scratch), released together (release) when the
// pass has read them for the last time.
struct FaMap {
	base  voidptr
	bytes usize
}

struct FaScratch {
mut:
	maps []FaMap
}

// fa_maps_add answers table `t` with `m` appended; fa_maps_wipe zeroes every slot of a table's
// block. A table of mappings (FaScratch.maps, the releaser's list, the statement arena's
// g_st_maps and g_st_free) keeps no address of a mapping after the mapping is released
// (https://github.com/cx-home/cx-core-code/issues/441): its block stays allocated after the
// munmap — the collector's permanent generation holds it — and the heap later carves objects at
// the released addresses, so a pair left in the block names an unrelated object, kept once a
// store dirties the block. So a table grows here, not by `<<`: the block it leaves is zeroed (its
// pairs are the new block's), and a release wipes the block once its mappings are unmapped or
// handed on.
fn fa_maps_add(t []FaMap, m FaMap) []FaMap {
	if t.len < t.cap {
		mut u := unsafe { t }
		u << m
		return u
	}
	mut u := []FaMap{len: t.len, cap: if t.cap < 8 { 8 } else { t.cap * 2 }}
	if t.len > 0 {
		unsafe { C.memcpy(u.data, t.data, usize(t.len) * sizeof(FaMap)) }
	}
	fa_maps_wipe(t)
	u << m
	return u
}

fn fa_maps_wipe(t []FaMap) {
	if t.cap > 0 && !isnil(t.data) {
		unsafe { C.memset(t.data, 0, usize(t.cap) * sizeof(FaMap)) }
	}
}

// fa_scratch_min — an array of fewer bytes comes from the heap (fa_unfilled); fa_scratch_piece —
// the bytes of one mapping of a paged array
const fa_scratch_min = 4 << 20
const fa_scratch_piece = 2 << 20

// fa_scratch answers an array of n slots, not zero-filled, that every worker of a pass writes
// once (a per-group layout, a partition run array) — like fa_unfilled, but a big one is fresh
// pages mapped in pieces of fa_scratch_piece bytes over one reserved range (cx-private#1957).
// The first write of a page is a fault, and the faults of one mapping are served one at a time:
// 16 workers first writing one 80 MB heap array took 9-11 ms where the same range in pieces took
// 2 ms (macOS, measured; elsewhere, and when a mapping is refused, the array is fa_unfilled's).
// The array is not the heap's: it never grows, holds no reference, and `sc.release()` unmaps it —
// nothing reads it after that.
fn fa_scratch[T](mut sc FaScratch, n int) []T {
	$if macos {
		least := if g_fa_scratch_min > 0 { g_fa_scratch_min } else { fa_scratch_min }
		want := usize(n) * sizeof(T)
		if want >= usize(least) {
			// slice 4e: a new array is mapped only once the mappings a release handed to the releaser
			// are unmapped — the peak stays what it was (one atomic read when nothing is pending)
			fa_scratch_settle()
			page := usize(16384)
			bytes := (want + page - 1) & ~(page - 1)
			piece0 := if g_fa_scratch_min > 0 { usize(g_fa_scratch_min) } else { usize(fa_scratch_piece) }
			piece := (piece0 + page - 1) & ~(page - 1)
			base := unsafe { C.mmap(nil, bytes, C.PROT_NONE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
			if isize(base) != -1 {
				mut ok := true
				mut at := usize(0)
				mut pieces := 0
				for at < bytes {
					m := if at + piece > bytes { bytes - at } else { piece }
					got := unsafe {
						C.mmap(voidptr(usize(base) + at), m, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON | C.MAP_FIXED,
							-1, 0)
					}
					if isize(got) == -1 {
						ok = false
						break
					}
					at += m
					pieces++
				}
				stdatomic.add_u64(&g_fa_scratch_pieces, pieces)
				if ok {
					if stdatomic.load_u64(&g_fa_scratch_pending) > 0 {
						stdatomic.add_u64(&g_fa_scratch_map_pending, 1)
					}
					sc.maps = fa_maps_add(sc.maps, FaMap{base, bytes})
					// a run pass's workers map their blocks at once (fa_run_pages): counted atomically
					stdatomic.add_u64(&g_fa_scratch_maps, 1)
					stdatomic.add_u64(&g_fa_scratch_live, 1)
					mut a := []T{}
					unsafe {
						a.data = base
						a.len = n
						a.cap = n
					}
					return a
				}
				unsafe { C.munmap(base, bytes) }
			}
		}
	}
	return fa_unfilled[T](n)
}

// FaLazy — a lazily paged array (fa_scratch_lazy, slice 4c-c): its range reserved once, its
// pieces mapped in order as a writer's offset first enters them (reach). base 0: not lazy (the
// heap's array, or mapped whole) — reach does nothing.
struct FaLazy {
mut:
	base   usize
	bytes  usize
	piece  usize
	mapped usize // the bytes from base mapped so far (a whole number of pieces, or bytes)
}

// fa_scratch_lazy answers an array of n slots like fa_scratch, but a big one's range is only
// reserved (PROT_NONE, one call) and lz records it: the writer calls lz.reach(end) before it
// writes below byte `end` — once a claimed chunk, never in a row loop — and only the pieces it
// enters are mapped (https://github.com/cx-home/cx-core-code/issues/270 slice 4c-c: a claiming
// worker's own buffer is reserved for the list's rows but holds only the chunks it claims; 16
// workers mapping the whole 80 MB each took 656 mmap calls on the address space's one lock at the
// start of the pass). sc.release() unmaps the reserved range in one call, pieces and all.
fn fa_scratch_lazy[T](mut sc FaScratch, n int, mut lz FaLazy) []T {
	$if macos {
		least := if g_fa_scratch_min > 0 { g_fa_scratch_min } else { fa_scratch_min }
		want := usize(n) * sizeof(T)
		if want >= usize(least) {
			page := usize(16384)
			bytes := (want + page - 1) & ~(page - 1)
			piece0 := if g_fa_scratch_min > 0 { usize(g_fa_scratch_min) } else { usize(fa_scratch_piece) }
			// slice 4e: as fa_scratch — reserved only once the handed-over mappings are unmapped
			fa_scratch_settle()
			base := unsafe { C.mmap(nil, bytes, C.PROT_NONE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
			if isize(base) != -1 {
				if stdatomic.load_u64(&g_fa_scratch_pending) > 0 {
					stdatomic.add_u64(&g_fa_scratch_map_pending, 1)
				}
				sc.maps = fa_maps_add(sc.maps, FaMap{base, bytes})
				stdatomic.add_u64(&g_fa_scratch_maps, 1)
				stdatomic.add_u64(&g_fa_scratch_live, 1)
				lz.base = usize(base)
				lz.bytes = bytes
				lz.piece = (piece0 + page - 1) & ~(page - 1)
				lz.mapped = 0
				mut a := []T{}
				unsafe {
					a.data = base
					a.len = n
					a.cap = n
				}
				return a
			}
		}
	}
	lz.base = 0
	return fa_unfilled[T](n)
}

// reach maps the lazy array's pieces until its first `end` bytes are mapped (fresh zero pages,
// each piece a mapping of its own: the faults of one mapping are served one at a time). A piece
// the system refuses over the reserved range cannot be given back to the heap mid-pass: the
// process stops with the reason (as an allocation that fails does).
fn (mut lz FaLazy) reach(end usize) {
	$if macos {
		if lz.base == 0 || end <= lz.mapped {
			return
		}
		lim := if end > lz.bytes { lz.bytes } else { end }
		mut pieces := 0
		for lz.mapped < lim {
			m := if lz.mapped + lz.piece > lz.bytes { lz.bytes - lz.mapped } else { lz.piece }
			got := unsafe {
				C.mmap(voidptr(lz.base + lz.mapped), m, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON | C.MAP_FIXED,
					-1, 0)
			}
			if isize(got) == -1 {
				panic('fa_scratch_lazy: a piece of ${m} bytes of a reserved range was refused')
			}
			lz.mapped += m
			pieces++
		}
		stdatomic.add_u64(&g_fa_scratch_pieces, pieces)
	}
}

// release unmaps the pass's paged scratch arrays; the arrays are not read again. On macOS the
// mappings go to the releaser thread (fa_scratch_hand, slice 4e): 16 x 80 MB unmapped on the
// query's thread was the largest single part of g4's query outside its route. With the switch off
// (CX_FUSED_SCRATCH_ASYNC=0, g_fa_scratch_async_off) or no releaser to be had, they are unmapped here.
fn (mut sc FaScratch) release() {
	$if macos {
		if sc.maps.len > 0 && !fa_scratch_hand(sc.maps) {
			for m in sc.maps {
				unsafe { C.munmap(m.base, m.bytes) }
				stdatomic.add_u64(&g_fa_scratch_caller_unmaps, 1)
				stdatomic.sub_u64(&g_fa_scratch_live, 1)
			}
		}
	}
	// unmapped, or the releaser's (its list holds its own copies): no pair stays in this block
	fa_maps_wipe(sc.maps)
	sc.maps = []FaMap{}
}

// fa_runs_release drops the partition runs (fa_intern_runs) once the partitions are folded.
fn fa_runs_release(mut fp FaPlan) {
	fp.irun_ent = []u32{}
	fp.irun_hash = []u32{}
	fp.irun_code = []i64{}
	fp.irun_i = [][]i64{}
	fp.irun_f = [][]f64{}
	fp.irun_ok = [][]bool{}
	fp.irun_seg = []int{}
	fp.irun_soff = []int{}
	fp.irun_scr.release()
}

// https://github.com/cx-home/cx-core-code/issues/270 slice 4e (g4): a pass's paged scratch is
// unmapped off the query's thread. g_fa_scratch_caller_unmaps counts the mappings FaScratch.release
// unmapped on its caller's thread (0 with the releaser on); g_fa_scratch_handed those it handed to
// the releaser; g_fa_scratch_pending those handed over and not yet unmapped; g_fa_scratch_map_pending
// the arrays fa_scratch mapped while a handed-over mapping was still pending (0: the peak does not
// rise). fa_scratch_async_env_off (CX_FUSED_SCRATCH_ASYNC=0) and g_fa_scratch_async_off (a test's):
// unmapped on the caller, as before (fused_scratch_release_test.v reads them all).
__global g_fa_scratch_caller_unmaps = u64(0)
__global g_fa_scratch_handed = u64(0)
__global g_fa_scratch_pending = u64(0)
__global g_fa_scratch_map_pending = u64(0)
__global g_fa_scratch_async_off = false

const fa_scratch_async_env_off = os.getenv('CX_FUSED_SCRATCH_ASYNC') == '0'

// FaReleaser — the one process-wide thread that unmaps the mappings FaScratch.release hands it
// (slice 4e): started on first use, parked on `wake`; `list` (under fa_releaser_mu) holds the
// mappings handed over and not yet taken; `busy` is held while a taken batch is unmapped, so a
// waiter (fa_scratch_settle) sleeps on it rather than spinning.
@[heap]
struct FaReleaser {
mut:
	wake &sync.Semaphore = unsafe { nil }
	busy &sync.Mutex     = unsafe { nil }
	list []FaMap
}

__global g_fa_releaser = &FaReleaser(unsafe { nil })

const fa_releaser_mu = sync.new_mutex()

// fa_scratch_hand gives mappings `maps` to the releaser, which unmaps them and lowers
// g_fa_scratch_live; false — the switch is off — and the caller unmaps them.
fn fa_scratch_hand(maps []FaMap) bool {
	if fa_scratch_async_env_off || g_fa_scratch_async_off {
		return false
	}
	fa_releaser_mu.lock()
	if isnil(g_fa_releaser) {
		mut nr := &FaReleaser{
			wake: sync.new_semaphore()
			busy: sync.new_mutex()
		}
		g_fa_releaser = nr
		spawn fa_releaser_run(mut nr)
	}
	mut r := g_fa_releaser
	// pending before the list holds them: a settle that reads 0 has nothing of these to wait for
	stdatomic.add_u64(&g_fa_scratch_pending, maps.len)
	for m in maps {
		r.list = fa_maps_add(r.list, m)
	}
	fa_releaser_mu.unlock()
	stdatomic.add_u64(&g_fa_scratch_handed, maps.len)
	r.wake.post()
	return true
}

// fa_releaser_run is the releaser's loop: each wake unmaps every mapping handed over so far, one
// taken off the list at a time (a copy on its own stack: the thread holds no reference into the
// heap); a mapping counts as live, and pending, until it is unmapped. It allocates nothing.
fn fa_releaser_run(mut r FaReleaser) {
	for {
		r.wake.wait()
		r.busy.lock()
		for {
			fa_releaser_mu.lock()
			if r.list.len == 0 {
				fa_releaser_mu.unlock()
				break
			}
			m := r.list.pop()
			// the slot it left: the mapping's address is this thread's alone now
			unsafe { C.memset(&u8(r.list.data) + usize(r.list.len) * sizeof(FaMap), 0, sizeof(FaMap)) }
			fa_releaser_mu.unlock()
			$if macos {
				unsafe { C.munmap(m.base, m.bytes) }
			}
			stdatomic.sub_u64(&g_fa_scratch_live, 1)
			stdatomic.sub_u64(&g_fa_scratch_pending, 1)
		}
		r.busy.unlock()
	}
}

// fa_scratch_settle answers once no mapping a release handed over is still pending: a test that
// reads g_fa_scratch_live or a resident size after a query calls it first, and fa_scratch before
// it maps. One atomic read when nothing is pending; else it waits on the releaser's batch (busy)
// and, between the hand-over and the releaser's wake, a short sleep.
fn fa_scratch_settle() {
	if stdatomic.load_u64(&g_fa_scratch_pending) == 0 {
		return
	}
	for stdatomic.load_u64(&g_fa_scratch_pending) > 0 {
		mut r := g_fa_releaser
		if !isnil(r) {
			r.busy.lock()
			r.busy.unlock()
		}
		if stdatomic.load_u64(&g_fa_scratch_pending) > 0 {
			time.sleep(20 * time.microsecond)
		}
	}
}

// fa_intern_runs lists the rows of a one-part text key by hash partition on w workers, each row
// with its hash and its read cells (cx-private#1957; columnar.md §5.3): each worker counts its
// chunk range's rows per partition, then writes them into the partitions' runs in row order
// (fa_irun_list). No row is coded here: a partition's walk (fa_irun_fold) codes its strings and
// folds its groups from the run in one pass, so a row's cells are read from their chunk once, in
// row order, and the only read by partition entry is the string a probe compares.
fn fa_intern_runs(l &cx.ShapedRecordList, p &FlPlan, mut fp FaPlan, t int, fan int) {
	nch := l.chunks.len
	mut cols := []&cx.Column{}
	mut dicts := []&cx.Column{}
	if !fp.pack {
		cols, dicts = fa_text_cols(l, fp.parts[0])
	}
	w := if t > nch { nch } else { t }
	// the partitions: one a worker, or `fan` a worker (fa_part_fan: a near-unique packed key)
	np := w * fan
	fpc := unsafe { &fp }
	pack := fp.pack
	// https://github.com/cx-home/cx-core-code/issues/270 (design slice 6): one list pass through
	// blocks, no count pass — range i's region is its rows and a last block's slack a partition
	blk := !fa_irun_blocks_env_off && !g_fa_irun_blocks_off
	mut cnts := [][]int{}
	if !blk {
		cnts = [][]int{len: w}
		g_fa_irun_count_runs++
		fw_run_part(w, fn [l, fpc, cols, dicts, nch, w, np, pack, mut cnts] (i int) {
			if pack {
				cnts[i] = fa_prun_count(l, fpc, nch * i / w, nch * (i + 1) / w, np)
			} else {
				cnts[i] = fa_irun_count(cols, dicts, l.starts, nch * i / w, nch * (i + 1) / w, np)
			}
		})
	}
	fa_irun_place(l, p, mut fp, cnts, w, np, fan, cols, dicts)
}

// fa_irun_place lays out the run route's arrays and lists every row into them (fa_irun_list) —
// fa_intern_runs' second half, and the selection's (fa_intern_runs_sel, fused_sel_agg.v), whose
// counts are its kept rows'. `cnts`: the workers' partition counts (w workers, np partitions),
// laid out in row order; none (len 0): the one-pass list through blocks
// (https://github.com/cx-home/cx-core-code/issues/270 design slice 6), every row of the list.
fn fa_irun_place(l &cx.ShapedRecordList, p &FlPlan, mut fp FaPlan, cnts [][]int, w int, np int, fan int, cols []&cx.Column, dicts []&cx.Column) {
	nch := l.chunks.len
	blk := cnts.len == 0
	bsz := if blk { fa_irun_block } else { 0 }
	mut starts := [][]int{cap: w}
	mut pstart := []int{len: np + 1}
	mut bases := []int{len: w + 1}
	mut at := 0
	if blk {
		for i in 0 .. w {
			bases[i] = at
			starts << []int{len: np}
			at += l.starts[nch * (i + 1) / w] - l.starts[nch * i / w] + np * bsz
		}
		bases[w] = at
	} else {
		// partition p's rows: range 0's, then range 1's, ... — in row order
		for _ in 0 .. w {
			starts << []int{len: np}
		}
		for pp in 0 .. np {
			pstart[pp] = at
			for i in 0 .. w {
				starts[i][pp] = at
				at += cnts[i][pp]
			}
		}
		pstart[np] = at
	}
	g_fa_ph[1] = time.sys_mono_now()
	// the run arrays' slots: the counted rows (every row, or a selection's kept ones), or with
	// blocks every row and each range's slack
	n := at
	nc := fp.cols.len
	fp.irun_ent = fa_scratch[u32](mut fp.irun_scr, n)
	fp.irun_hash = fa_scratch[u32](mut fp.irun_scr, n)
	if fp.pack {
		fp.irun_code = fa_scratch[i64](mut fp.irun_scr, n)
	}
	fp.irun_i = [][]i64{len: nc}
	fp.irun_f = [][]f64{len: nc}
	fp.irun_ok = [][]bool{len: nc}
	for ci in 0 .. nc {
		if fp.flt[ci] {
			fp.irun_f[ci] = fa_scratch[f64](mut fp.irun_scr, n)
		} else {
			fp.irun_i[ci] = fa_scratch[i64](mut fp.irun_scr, n)
		}
		if fp.nul[ci] {
			fp.irun_ok[ci] = fa_scratch[bool](mut fp.irun_scr, n)
		}
	}
	fp.irun_off = pstart
	fp.irun_seg = []int{}
	fp.irun_soff = []int{}
	fp.irun_np = np
	fp.irun_walk = []bool{len: nc}
	for ci in 0 .. nc {
		mut ok := fp.lay[ci] && !fp.nul[ci]
		for o in fp.outs {
			if o.op == .corr && o.col2 == ci {
				ok = false
			}
			if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || o.col != ci {
				continue
			}
			if !((fp.flt[ci] && o.op in [.sum, .mean] && !o.skip)
				|| (!fp.flt[ci] && o.op in [.max, .min])) {
				ok = false
			}
		}
		fp.irun_walk[ci] = ok
	}
	// a near-unique packed key (fan: fa_part_fan) whose only fold is one walked float sum or mean
	// and a count: its partitions fold into records (fa_irun_fold_rec), each row's first row a u32
	fp.irun_rec = fan > 1 && fa_irun_rec_ok(fp) && fp.irun_walk.len == 1 && fp.irun_walk[0]
		&& i64(l.starts[nch]) < i64(max_u32)
	g_fa_intern_part_runs++
	fpp := unsafe { &fp }
	mut blks := []FaIrunBlk{len: w}
	fw_run_part(w, fn [l, p, fpp, cols, dicts, nch, w, np, starts, bases, bsz, mut blks] (i int) {
		blks[i] = fa_irun_list(l, p, fpp, cols, dicts, nch * i / w, nch * (i + 1) / w, np, starts[i],
			bases[i], bsz)
	})
	if blk {
		// each partition's entry ranges: range 0's blocks in the order taken, then range 1's, ...
		// — in row order; a block that follows the partition's previous one extends its range
		mut segs := [][]int{len: np}
		for i in 0 .. w {
			bl := blks[i]
			for k, pp in bl.parts {
				lo := bases[i] + k * bsz
				c := bl.cur[pp]
				hi := if c <= lo + bsz { c } else { lo + bsz }
				m := segs[pp].len
				if m > 0 && segs[pp][m - 1] == lo {
					segs[pp][m - 1] = hi
				} else {
					segs[pp] << lo
					segs[pp] << hi
				}
			}
		}
		mut soff := []int{len: np + 1}
		mut flat := []int{}
		for pp in 0 .. np {
			soff[pp] = flat.len
			flat << segs[pp]
		}
		soff[np] = flat.len
		fp.irun_seg = flat
		fp.irun_soff = soff
		g_fa_irun_block_runs++
	}
	g_fa_ph[2] = time.sys_mono_now()
}

// fa_irun_segs answers partition pp's run as entry ranges (lo, hi pairs, in row order): the
// blocks' ranges of a one-pass list, else the one counted range.
fn fa_irun_segs(fp &FaPlan, pp int) []int {
	if fp.irun_soff.len > 0 {
		return fp.irun_seg[fp.irun_soff[pp]..fp.irun_soff[pp + 1]]
	}
	return [fp.irun_off[pp], fp.irun_off[pp + 1]]
}

// fa_int_chunks_span answers the least bound and the span of one-part int key field `f` over
// chunks [c_lo, c_hi) of `l` from each chunk's sealed bounds (cx.Column.int_bounds), or none when
// a chunk keeps none or the span reaches `lim` values (fa_direct_span; #339 S4): span 0
// (https://github.com/cx-home/cx-core-code/issues/270 slice 4a).
fn fa_int_chunks_span(l &cx.ShapedRecordList, f int, c_lo int, c_hi int, lim int) (i64, int) {
	mut lo := i64(0)
	mut hi := i64(0)
	for chi in c_lo .. c_hi {
		a, b := l.chunks[chi].col(f).int_bounds() or { return i64(0), 0 }
		if chi == c_lo || a < lo {
			lo = a
		}
		if chi == c_lo || b > hi {
			hi = b
		}
	}
	if hi < lo || u64(hi) - u64(lo) >= u64(lim) {
		return i64(0), 0
	}
	return lo, int(hi - lo) + 1
}

// fa_direct_open finds each of a chunk's rows' groups at its key value (read at the column's
// stored width, T) less `lo` in slot map `pm`: a value met for the first time opens the next
// group, writing its key and first row in place (the arrays sized before the chunk loop). It
// answers the groups opened so far (n0 before the chunk).
@[direct_array_access]
fn fa_direct_open[T](kp &T, rows int, row int, lo i64, pm &int, pc &i64, pf &int, pg &int, n0 int) int {
	mut n := n0
	for i in 0 .. rows {
		unsafe {
			v := i64(kp[i])
			x := int(v - lo)
			mut g := pm[x]
			if g < 0 {
				g = n
				n++
				pm[x] = g
				pc[g] = v
				pf[g] = row + i
			}
			pg[i] = g
		}
	}
	return n
}

// fa_part_open opens a range's new local group: its first row r, a zero count and nc zero int sums.
@[inline]
fn fa_part_open(mut pt FaPart, r int, nc int) {
	pt.first << r
	pt.counts << 0
	for _ in 0 .. nc {
		pt.sum << 0
		pt.pmax << 0
		pt.pmin << 0
		pt.nn << 0
	}
}

// fa_scan scans chunks [c_lo, c_hi) of `l`, whose first row is row0. The per-row loops read and
// write the arrays through their buffers (no bounds check or element copy per row); a chunk's
// rows' groups go in one buffer of chunk_rows_max the range reuses. With `cl` (slice 4c,
// fa_seg_claim_new) worker `w` claims its chunks from cl.next instead (c_lo, c_hi, row0 and nrows
// are every chunk's): a chunk's cells go to the worker's own buffer (pt.segbuf, slice 4c-b) at its
// running offset (cl.off) and its local groups' offsets to its row of cl.tab.
fn fa_scan(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, c_lo int, c_hi int, row0 int, nrows int, cl &FaSegClaim, w int) FaPart {
	claim := !isnil(cl)
	// https://github.com/cx-home/cx-core-code/issues/339 S5b: this scan is the pass's one part (its
	// range every chunk, no claim) — one row walk, the checked add only (fa_rowpass_ok)
	one := fa_rowpass_ok(l, fp, c_lo, c_hi, claim)
	k := fp.parts.len
	nc := fp.cols.len
	kk := fp.kk()
	any_lay := fp.lay.any(it)
	// https://github.com/cx-home/cx-core-code/issues/270 (fa_seg_ok): the laid-out float cells go into each local
	// group's segments as each chunk's groups are found — no row-to-group array over the range, no
	// placing pass after the scan
	seg := any_lay && fa_seg_ok(fp)
	lay_rows := any_lay && !seg
	mut segc := []int{}
	if seg {
		for ci in 0 .. nc {
			if fp.lay[ci] {
				segc << ci
			}
		}
	}
	nl := segc.len
	mut segcnt := []int{}
	mut pt := FaPart{
		tab: fa_route_table(fp)
	}
	// https://github.com/cx-home/cx-core-code/issues/270 slice 4a (seg_noalloc, H2O g4): a one-part int key whose
	// chunks' sealed bounds span fewer than fa_direct_span(nrows) values finds a row's group at its value less
	// the least bound (dslot) — the slot map, the groups' seven arrays (at most the span's or the
	// range's rows' groups) and the segment offsets sized once here, so the chunk loop makes and
	// grows no array and widens no map (fa_scan_ptrs). dcap: the groups the arrays hold.
	mut dix := false
	mut dlo := i64(0)
	mut dslot := []int{}
	mut dcap := 0
	if k == 1 && !fp.kdict[0] && !fp.ktext[0] && !fp.pack && !fp.runs && !fa_scan_direct_env_off
		&& !g_fa_scan_direct_off && c_hi > c_lo && nrows > 0 {
		// slice 4c: the claim's bound and span, read once over every chunk by fa_seg_claim_new
		mut lo := i64(0)
		mut span := 0
		if claim {
			lo = cl.dlo
			span = cl.span
		} else {
			lo, span = fa_int_chunks_span(l, fp.parts[0], c_lo, c_hi, fa_direct_span(nrows))
		}
		if span > 0 {
			dix = true
			if span > fa_direct_floor_now() {
				stdatomic.add_u64(&g_fa_direct_wide, 1)
			}
			dlo = lo
			dcap = if claim { cl.dcap } else if span < nrows { span } else { nrows }
			dslot = []int{len: span, init: -1}
			pt.tab.codes = []i64{len: dcap}
			pt.first = []int{len: dcap}
			pt.counts = []int{len: dcap}
			pt.sum = []i64{len: dcap * nc}
			pt.pmax = []i64{len: dcap * nc}
			pt.pmin = []i64{len: dcap * nc}
			pt.nn = []int{len: dcap * nc}
			if seg {
				segcnt = []int{len: dcap + 1}
			}
			if seg && !claim {
				nch := c_hi - c_lo
				// each chunk's offsets: its groups so far + 1 (at most dcap + 1)
				so := i64(nch) * i64(dcap + 1)
				socap := if so > i64(1) << 24 { 1 << 24 } else { int(so) }
				pt.sego = []int{cap: socap}
				pt.segs0 = []int{cap: nch}
				pt.segng = []int{cap: nch}
			}
		}
	}
	if fp.tops.len > 0 {
		// cx-core-code#339 T1: the top-N runs, grown as the groups open
		pt.topr = fa_top_scan_new(fp)
	}
	// cx-core-code#309: a run pass's per-group arrays and its rows' group array from one paged
	// block the range's rows long (fa_run_pages) — no growth, no allocation under the heap's lock
	paged := fp.runs && !fa_run_size_off && !fa_run_pages_off && !g_fa_run_pages_off && nrows > 0
		&& fa_run_pages(mut pt, nrows, nc, any_lay)
	// cx-core-code#309 piece 82 (run_fresh): a paged block is fresh pages, every byte zero — a
	// group opened in it writes its key and first row only (fa_run_open_w), until a reserve below
	// would put the arrays on the heap
	mut zpaged := paged && !fa_run_fresh_env_off && !g_fa_run_fresh_off
	mut freshed := false
	defer {
		if freshed {
			stdatomic.add_u64(&g_fa_run_fresh, 1)
		}
	}
	// https://github.com/cx-home/cx-core-code/issues/339 S5: the one part's scan sums its fp.fsc
	// columns (fa_fsum_plan) — never a claiming worker's chunks, which are not in row order
	fsums := fp.fsc.len > 0
	if fsums && (claim || fp.runs) {
		pt.bail = true
		return pt
	}
	if fsums && dix {
		fa_fsum_room(mut pt, fp, dcap)
	}
	mut warm := u64(0)
	if claim && !dix {
		// fa_seg_claim_new answers a claim only for a key read at its value (no other shape)
		pt.bail = true
		return pt
	}
	// slice 4c-b (g4): a claiming worker lays its chunks' cells in its OWN paged scratch, reserved
	// for the list's rows (it may claim any of them) and touched only as it claims — at its running
	// offset `own`; the chunk table keeps each chunk's offset (cl.off) beside its owner
	mut own := i64(0)
	own_cap := i64(nrows) * i64(nl)
	// slice 4c-c: that reservation is lazy (fa_scratch_lazy) — a piece is mapped when the running
	// offset first enters it (lz.reach, once a claimed chunk), not the whole list's before the
	// first chunk
	mut lz := FaLazy{}
	if seg && claim && nrows > 0 {
		pt.segbuf = fa_scratch_lazy[f64](mut pt.scr, nrows * nl, mut lz)
		unsafe {
			pb := &voidptr(cl.bufs.data)
			pb[w] = pt.segbuf.data
		}
	}
	if seg && nrows > 0 && !claim {
		// every cell of the range's blocks is written by its chunk's pass below
		// slice 4a: paged scratch (fresh pages mapped in pieces, released with the pass's other
		// scratch after the fold) — no residency ask of a heap span
		if dix {
			pt.segbuf = fa_scratch[f64](mut pt.scr, nrows * nl)
		} else {
			sb, sa := sg_un_ask[f64](nrows * nl)
			unsafe {
				pt.segbuf = sb
			}
			if sa {
				warm++
			}
		}
	}
	if lay_rows && !paged {
		// every row's slot is written by its chunk's pass below
		gb, ga := sg_un_ask[int](nrows)
		unsafe {
			pt.gid = gb
		}
		if ga {
			warm++
		}
	}
	pgid := unsafe { &int(pt.gid.data) }
	// (piece P23, slice G: this pass's cells, rows' groups, key codes and chunk groups die with it —
	// the statement's arena's on its threads, sg_un_ask in fused_stmt_tmp.v)
	// cx-core-code#309 piece 76 (unfilled): a chunk's key codes and its rows' groups are written
	// before they are read (fa_codes / a key cell, a row's group), so neither buffer is zero-filled
	mut codes := []i64{}
	if dix {
		// no key codes: a row's group is at its value
	} else if fa_unfilled_off {
		codes = []i64{len: cx.chunk_rows_max * kk}
	} else {
		cb, ca := sg_un_ask[i64](cx.chunk_rows_max * kk)
		unsafe {
			codes = cb
		}
		if ca {
			warm++
		}
	}
	// a chunk's rows' groups: the range's row-group array at the chunk's rows when a column is laid
	// out (written once, where fa_place reads them), else one buffer the chunks reuse
	mut gs := []int{}
	if !lay_rows {
		if dix {
			gs = fa_scratch[int](mut pt.scr, cx.chunk_rows_max)
		} else if fa_unfilled_off {
			gs = []int{len: cx.chunk_rows_max}
		} else {
			gb, ga := sg_un_ask[int](cx.chunk_rows_max)
			unsafe {
				gs = gb
			}
			if ga {
				warm++
			}
		}
	}
	if warm > 0 {
		stdatomic.add_u64(&g_fa_scan_warm, int(warm))
	}
	if !fa_unfilled_off {
		stdatomic.add_u64(&g_fa_scan_unfilled, 1)
	}
	mut pg := unsafe { &int(gs.data) }
	// a one-part dictionary key: the dictionary index is the group's slot
	one_dict := k == 1 && fp.kdict[0]
	mut dmap := []int{}
	// a one-part int key whose values span fewer than fa_direct_span(nrows) (imap.lim): the value less the least value
	// seen is the group's slot (FaIntMap); a chunk that widens it past the span goes
	// on by hash from there (each group is in the hash table from its first row, so both find it)
	mut one_int := k == 1 && !fp.kdict[0] && !fp.ktext[0]
	mut imap := FaIntMap{
		lim: fa_direct_span(nrows)
	}
	// a packed tuple key of at most fa_pack_span codes: the code is the group's slot (each group
	// is in the hash table from its first row too, so the merge reads its code there)
	pack_idx := fp.pack && (i64(1) << u32(fp.pbits)) <= fa_pack_span
	mut pmap := []int{}
	if pack_idx {
		pmap = []int{len: 1 << u32(fp.pbits), init: -1}
	}
	mut row := row0
	mut at := 0
	mut rprev := i64(0)
	// cx-core-code#309: a run pass that sums no int column counts a group's rows from its run
	// (fa_run_open_w), not by a second walk of the rows' groups
	run_cnt := fp.runs && !fa_run_count_env_off && !g_fa_run_count_off && !fp.isum.any(it)
	mut counted := false
	defer {
		if counted {
			stdatomic.add_u64(&g_fa_run_counted, 1)
		}
	}
	// cx-core-code#339 S2: a new group's cells written in place (push), in room made once a chunk;
	// the groups this pass opened by appends (napp) and in place (nptr)
	push := !fa_push_env_off && !g_fa_push_off
	mut napp := 0
	mut nptr := 0
	defer {
		if napp > 0 {
			stdatomic.add_u64(&g_fa_push_appends, napp)
		}
		if nptr > 0 {
			stdatomic.add_u64(&g_fa_push_ptr, nptr)
		}
	}
	// the pass's allocations: the arrays' buffers compared chunk to chunk (g_fa_scan_pass_allocs)
	mut ptrs := fa_scan_ptrs(&pt, segcnt, dmap, imap.m, pmap)
	mut allocs := u64(0)
	defer {
		if allocs > 0 {
			stdatomic.add_u64(&g_fa_scan_pass_allocs, int(allocs))
		}
	}
	// https://github.com/cx-home/cx-core-code/issues/339 S3: the hashed branch's table is reserved once
	// from the rate the pass's first fa_size_probe hashed rows open groups at (the last quarter of them,
	// over the range's rows left; an eighth over, at most a group a row), as fa_part_fold sizes its
	// own, so its find re-makes no slots after them (g_fa_scan_late_grows); S3b: with wide slots a
	// chunk's codes are hashed first, then each row probed with a later row's slot prefetched
	probe_on := !fa_probe_env_off && !g_fa_probe_off
	pf_on := probe_on && pt.tab.wide && !fa_probe_pf_env_off && !g_fa_probe_pf_off
	// cx-core-code#339 S2-fix (b): only the pass's one part (its range every chunk, or the claims of a
	// one-worker pass) reserves its table from its first rows; with more parts each reserved for its
	// rows left as if it were the only part (g2's 10,000-group pair: ~0.7 of a part's rows in every
	// part), so a part's table grows with the groups it opens
	one_part := if claim { cl.t == 1 } else { c_lo == 0 && c_hi == l.chunks.len }
	mut hseen := 0 // the hashed rows read so far
	mut hq3 := 0 // the groups after the first three quarters of fa_size_probe hashed rows
	mut hgrows0 := -1 // the table's re-makes after fa_size_probe hashed rows (-1: not read yet)
	mut hs := []u64{} // a chunk's codes' hashes (S3b)
	mut pfc := u64(0)
	defer {
		if hgrows0 >= 0 && pt.tab.grows > hgrows0 {
			stdatomic.add_u64(&g_fa_scan_late_grows, pt.tab.grows - hgrows0)
		}
		if pfc > 0 {
			stdatomic.add_u64(&g_fa_probe_pf_chunks, int(pfc))
		}
	}
	// slice 4c: the next chunk — the range's in order, or one claimed from cl.next
	mut cnext := c_lo
	mut scanned := 0
	mut last_chi := -1 // the highest chunk this worker claimed
	mut prev_chi := -1 // the chunk it claimed before this one
	for {
		mut chi := 0
		if claim {
			x := int(C.atomic_fetch_add_u64(voidptr(&cl.next), 1))
			if x >= cl.nch {
				break
			}
			chi = if cl.rev { cl.nch - 1 - x } else { x }
			row = l.starts[chi]
			at = row
			if prev_chi >= 0 {
				d := if chi > prev_chi { 1 } else { -1 }
				if pt.cdir == 0 {
					pt.cdir = d
				} else if pt.cdir != d {
					pt.cdir = 2
				}
			}
		} else {
			if cnext >= c_hi {
				break
			}
			chi = cnext
			cnext++
		}
		ch := l.chunks[chi]
		rows := ch.rows
		if scanned > 0 {
			now := fa_scan_ptrs(&pt, segcnt, dmap, imap.m, pmap)
			allocs += fa_ptrs_moved(ptrs, now)
			ptrs = now
		}
		scanned++
		low := claim && last_chi >= 0 && chi < last_chi
		if claim && chi > last_chi {
			last_chi = chi
		}
		prev_chi = chi
		if lay_rows {
			pg = unsafe { pgid + at }
		}
		if fp.runs {
			// the key in non-decreasing order (fa_runs_asc): a row opens a group when its key
			// differs from the row before it — no hash, the range's groups in key order
			c := ch.col(fp.parts[0])
			if !fa_run_size_off && pt.tab.codes.cap - pt.tab.n < rows {
				// room for the groups this chunk can open, and from the range's second chunk on
				// for the groups the rows left would open at the rate met so far (an eighth
				// over): the seven arrays grown once, not by doubling a push at a time — each
				// growth a copy and a large allocation under the heap's one lock
				mut want := rows
				if at > 0 {
					est := int(i64(pt.tab.n) * i64(nrows - at) / i64(at))
					want = if est + est / 8 > rows { est + est / 8 } else { rows }
					if want > nrows - at {
						want = nrows - at
					}
					g_fa_run_sized++
				}
				fa_run_reserve(mut pt, pt.tab.n + want, nc)
				zpaged = false
			}
			// cx-core-code#309: with room for a group a row in every array (the reserve above),
			// a group is opened by writing its cells in place and the lengths are set once a
			// chunk — an append was a call and a copy an array, seven a group; the key read at
			// the column's width
			n0 := pt.tab.n
			kw := c.width()
			kp := c.values_ptr()
			direct := !fa_run_open_off && kw in [1, 2, 4, 8] && !isnil(kp)
				&& pt.tab.codes.len == n0 && pt.first.len == n0 && pt.counts.len == n0
				&& pt.sum.len == n0 * nc && pt.pmax.len == n0 * nc && pt.pmin.len == n0 * nc
				&& pt.nn.len == n0 * nc && pt.tab.codes.cap - n0 >= rows && pt.first.cap - n0 >= rows
				&& pt.counts.cap - n0 >= rows && (nc == 0 || (pt.sum.cap / nc - n0 >= rows
				&& pt.pmax.cap / nc - n0 >= rows && pt.pmin.cap / nc - n0 >= rows
				&& pt.nn.cap / nc - n0 >= rows))
			if direct {
				mut n := 0
				// cx-core-code#309 (fa_run_open_w): with no int sum each group's rows are counted from
				// its run (run_cnt), and a row's group is written only where a laid-out column reads it
				wpg := any_lay || !run_cnt
				unsafe {
					pc := &i64(pt.tab.codes.data)
					pf := &int(pt.first.data)
					pcn := &int(pt.counts.data)
					psum := &i64(pt.sum.data)
					pmx := &i64(pt.pmax.data)
					pmn := &i64(pt.pmin.data)
					pnn := &int(pt.nn.data)
					n, rprev = fa_run_open_w(kp, kw, rows, row, nc, n0, rprev, pc, pf, pcn, psum, pmx, pmn, pnn, pg, wpg, run_cnt, !zpaged)
					pt.tab.codes.len = n
					pt.first.len = n
					pt.counts.len = n
					pt.sum.len = n * nc
					pt.pmax.len = n * nc
					pt.pmin.len = n * nc
					pt.nn.len = n * nc
				}
				pt.tab.n = n
				if zpaged {
					freshed = true
				}
				g_fa_run_direct++
				if run_cnt {
					// counted: no int sum to fold and no second walk
					counted = true
					row += rows
					at += rows
					continue
				}
			}
			for i in 0 .. rows {
				if direct {
					break
				}
				v := c.int_value(i)
				if pt.tab.n == 0 || v != rprev {
					rprev = v
					pt.tab.n++
					pt.tab.codes << v
					if push {
						fa_open_cells(mut pt, row + i, nc)
						nptr++
					} else {
						pt.first << row + i
						napp++
						pt.counts << 0
						for _ in 0 .. nc {
							pt.sum << 0
							pt.pmax << 0
							pt.pmin << 0
							pt.nn << 0
						}
					}
				}
				unsafe {
					pg[i] = pt.tab.n - 1
				}
			}
		} else if dix {
			c := ch.col(fp.parts[0])
			kw := c.width()
			kp := c.values_ptr()
			n0 := pt.tab.n
			pm := unsafe { &int(dslot.data) }
			pc := unsafe { &i64(pt.tab.codes.data) }
			pf := unsafe { &int(pt.first.data) }
			// a chunk with rows and no value buffer: no row's group can be read in place, and
			// pg[] must not keep the last chunk's groups — the walker answers. No shape reaches it
			// today: an int column with rows keeps its buffer (values_ptr is nil only while empty),
			// and a null-only column keeps no bounds (int_bounds: .integer only), so dix is off
			n := if rows == 0 {
				n0
			} else if isnil(kp) {
				-1
			} else {
				match kw {
					1 { fa_direct_open[i8](unsafe { &i8(kp) }, rows, row, dlo, pm, pc, pf, pg, n0) }
					2 { fa_direct_open[i16](unsafe { &i16(kp) }, rows, row, dlo, pm, pc, pf, pg, n0) }
					4 { fa_direct_open[i32](unsafe { &i32(kp) }, rows, row, dlo, pm, pc, pf, pg, n0) }
					8 { fa_direct_open[i64](unsafe { &i64(kp) }, rows, row, dlo, pm, pc, pf, pg, n0) }
					else { -1 }
				}
			}
			if n < 0 {
				// a width the reader does not know, or no buffer: the walker answers
				pt.bail = true
				return pt
			}
			pt.tab.n = n
			pt.iidx = true
			if low {
				// slice 4c: a chunk below one this worker claimed before — a group it holds may
				// have opened later in the rows; its first row is its least
				for i in 0 .. rows {
					unsafe {
						gi := pg[i]
						if row + i < pf[gi] {
							pf[gi] = row + i
						}
					}
				}
			}
		} else if one_dict {
			c := ch.col(fp.parts[0])
			d := c.dictionary() or {
				pt.bail = true
				return pt
			}
			for dmap.len < d.len() {
				dmap << -1
			}
			pd := unsafe { &int(dmap.data) }
			for i in 0 .. rows {
				ix := c.dict_index(i)
				mut g := unsafe { pd[ix] }
				if g < 0 {
					g = pt.tab.n
					pt.tab.n++
					pt.tab.codes << i64(ix)
					unsafe {
						pd[ix] = g
					}
					if push {
						fa_open_cells(mut pt, row + i, nc)
						nptr++
					} else {
						pt.first << row + i
						napp++
						pt.counts << 0
						for _ in 0 .. nc {
							pt.sum << 0
							pt.pmax << 0
							pt.pmin << 0
							pt.nn << 0
						}
					}
				}
				unsafe {
					pg[i] = g
				}
			}
		} else if one_int && imap.widen(ch.col(fp.parts[0]), rows) {
			c := ch.col(fp.parts[0])
			pm := unsafe { &int(imap.m.data) }
			ibase := imap.base
			pc := unsafe { &i64(codes.data) }
			for i in 0 .. rows {
				v := c.int_value(i)
				x := int(v - ibase)
				mut g := unsafe { pm[x] }
				if g < 0 {
					unsafe {
						pc[0] = v
					}
					g, _ = pt.tab.find(codes, 0)
					unsafe {
						pm[x] = g
					}
					if push {
						fa_open_cells(mut pt, row + i, nc)
						nptr++
					} else {
						pt.first << row + i
						napp++
						pt.counts << 0
						for _ in 0 .. nc {
							pt.sum << 0
							pt.pmax << 0
							pt.pmin << 0
							pt.nn << 0
						}
					}
				}
				unsafe {
					pg[i] = g
				}
			}
			pt.iidx = true
		} else if pack_idx {
			fa_codes(ch, fp, row, mut codes)
			pc := unsafe { &i64(codes.data) }
			pm := unsafe { &int(pmap.data) }
			for i in 0 .. rows {
				x := unsafe { pc[i] }
				mut g := unsafe { pm[x] }
				if g < 0 {
					g, _ = pt.tab.find(codes, i)
					unsafe {
						pm[x] = g
					}
					if push {
						fa_open_cells(mut pt, row + i, nc)
						nptr++
					} else {
						pt.first << row + i
						napp++
						pt.counts << 0
						for _ in 0 .. nc {
							pt.sum << 0
							pt.pmax << 0
							pt.pmin << 0
							pt.nn << 0
						}
					}
				}
				unsafe {
					pg[i] = g
				}
			}
		} else {
			one_int = false
			fa_codes(ch, fp, row, mut codes)
			mut i0 := 0
			if hgrows0 < 0 {
				// the pass's first fa_size_probe hashed rows, the groups they open read at the start
				// of their last quarter and at their end (S3)
				q := fa_size_probe - hseen
				nq := if rows < q { rows } else { q }
				for i in 0 .. nq {
					g, fresh := pt.tab.find(codes, i * kk)
					if fresh {
						if push {
							fa_open_cells(mut pt, row + i, nc)
							nptr++
						} else {
							fa_part_open(mut pt, row + i, nc)
							napp++
						}
					}
					unsafe {
						pg[i] = g
					}
					hseen++
					if hseen == fa_size_probe - fa_size_probe / 4 {
						hq3 = pt.tab.n
					}
				}
				i0 = nq
				if hseen == fa_size_probe {
					left := nrows - (row - row0) - nq
					n := pt.tab.n
					if probe_on && one_part && left > 0 && (n - hq3) * 2 > fa_size_probe / 4 {
						est := i64(n) + i64(left) * i64(n - hq3) / i64(fa_size_probe / 4)
						m := if est + est / 8 < i64(n + left) { int(est + est / 8) } else { n + left }
						pt.tab.reserve(m)
						pt.first.ensure_cap(m)
						pt.counts.ensure_cap(m)
						if nc > 0 {
							pt.sum.ensure_cap(m * nc)
							pt.pmax.ensure_cap(m * nc)
							pt.pmin.ensure_cap(m * nc)
							pt.nn.ensure_cap(m * nc)
						}
						stdatomic.add_u64(&g_fa_scan_sized, 1)
					}
					hgrows0 = pt.tab.grows
				}
			}
			if pf_on && rows - i0 > fa_pf_dist {
				// S3b: the chunk's codes hashed, then each row probed with the slot of the row
				// fa_pf_dist ahead asked for (its hash read at the table's mask of that moment)
				if hs.len < rows {
					hs = []u64{len: cx.chunk_rows_max}
				}
				ph := unsafe { &u64(hs.data) }
				pc := unsafe { &i64(codes.data) }
				for i in i0 .. rows {
					unsafe {
						ph[i] = fa_hash1(pc[i])
					}
				}
				for i in i0 .. rows {
					if i + fa_pf_dist < rows {
						pt.tab.prefetch(unsafe { ph[i + fa_pf_dist] })
					}
					g, fresh := pt.tab.find1(unsafe { pc[i] }, unsafe { ph[i] })
					if fresh {
						if push {
							fa_open_cells(mut pt, row + i, nc)
							nptr++
						} else {
							fa_part_open(mut pt, row + i, nc)
							napp++
						}
					}
					unsafe {
						pg[i] = g
					}
				}
				pfc++
			} else {
				for i in i0 .. rows {
					g, fresh := pt.tab.find(codes, i * kk)
					if fresh {
						if push {
							fa_open_cells(mut pt, row + i, nc)
							nptr++
						} else {
							fa_part_open(mut pt, row + i, nc)
							napp++
						}
					}
					unsafe {
						pg[i] = g
					}
				}
			}
		}
		mut lay_t0 := i64(0)
		if seg && fa_phases_on {
			lay_t0 = i64(time.sys_mono_now())
		}
		if seg {
			// the chunk's rows a local group, their offsets in the chunk's block (a column's part),
			// then each laid-out column's cells written at their group's next offset — a counting
			// sort of the chunk, its writes within the chunk's block
			ng := pt.tab.n
			if segcnt.len < ng + 1 {
				segcnt = []int{len: ng + ng / 2 + 16}
			}
			pcc := unsafe { &int(segcnt.data) }
			for x in 0 .. ng + 1 {
				unsafe {
					pcc[x] = 0
				}
			}
			for i in 0 .. rows {
				unsafe {
					pcc[pg[i] + 1]++
				}
			}
			mut pso := unsafe { &int(nil) }
			mut pbuf := unsafe { &f64(nil) }
			if claim {
				// slice 4c: the chunk's row of the one table, its cells at its own place in the
				// one buffer (its first row * the laid-out columns)
				pso = unsafe { &int(cl.tab.data) + chi * cl.w }
				mut acc := 0
				for x in 0 .. ng + 1 {
					acc += unsafe { pcc[x] }
					unsafe {
						pso[x] = acc
					}
				}
				unsafe {
					png := &int(cl.ng.data)
					pown := &int(cl.owner.data)
					png[chi] = ng
					pown[chi] = w
				}
				// slice 4c-b: the chunk's cells at this worker's running offset in its own buffer
				pbuf = unsafe { &f64(pt.segbuf.data) + int(own) }
				unsafe {
					poff := &i64(cl.off.data)
					poff[chi] = own
				}
				own += i64(rows) * i64(nl)
				if own > own_cap {
					// past the worker's own reservation (never: it is the list's rows)
					stdatomic.add_u64(&g_fa_seg_claim_shared, 1)
				}
				// slice 4c-c: the pieces this chunk's cells enter, mapped before they are written
				lz.reach(usize(own) * sizeof(f64))
			} else {
				o0 := pt.sego.len
				pt.segs0 << o0
				pt.segng << ng
				mut acc := 0
				for x in 0 .. ng + 1 {
					acc += unsafe { pcc[x] }
					pt.sego << acc
				}
				pso = unsafe { &int(pt.sego.data) + o0 }
				pbuf = unsafe { &f64(pt.segbuf.data) + at * nl }
			}
			for j in 0 .. nl {
				c := ch.col(p.exprs[fp.cols[segc[j]]].field)
				for x in 0 .. ng {
					unsafe {
						pcc[x] = pso[x]
					}
				}
				dst := unsafe { pbuf + j * rows }
				// slice 4a: a float64 column's cells read in place from its buffer, not a call a cell
				src := unsafe { &f64(c.values_ptr()) }
				if dix && !isnil(src) {
					for i in 0 .. rows {
						unsafe {
							lg := pg[i]
							y := pcc[lg]
							dst[y] = src[i]
							pcc[lg] = y + 1
						}
					}
					continue
				}
				for i in 0 .. rows {
					unsafe {
						lg := pg[i]
						y := pcc[lg]
						dst[y] = c.float_value(i)
						pcc[lg] = y + 1
					}
				}
			}
		}
		if seg && fa_phases_on {
			stdatomic.add_u64(&g_fa_ph_lay_ns, int(i64(time.sys_mono_now()) - lay_t0))
		}
		if pt.topr.len > 0 && !fa_top_scan_chunk(ch, p, fp, mut pt.topr, rows, pg, pt.tab.n) {
			// cx-core-code#339 T1: a NaN or a signed zero in a top-N column — the grouped pass's
			pt.bail = true
			return pt
		}
		if fsums {
			// https://github.com/cx-home/cx-core-code/issues/339 S5: the scan-summed float columns'
			// cells into their groups' sums, in row order, before the int fold (whose native
			// kernel ends the chunk)
			fa_fsum_room(mut pt, fp, pt.tab.n)
			fa_fsum_chunk(ch, p, fp, rows, pg, mut pt)
		}
		pcnt := unsafe { &int(pt.counts.data) }
		psum := unsafe { &i64(pt.sum.data) }
		pmx := unsafe { &i64(pt.pmax.data) }
		pmn := unsafe { &i64(pt.pmin.data) }
		pnn := unsafe { &int(pt.nn.data) }
		// the native kernel (cx-core-code#169, fused_kernel): the counts and every int fold in
		// one loop over the chunk's rows, in a `cx build --native` executable and its training run
		ran, kbail := fk_isum_chunk(ch, p, fp, rows, pg, pcnt, psum, pmx, pmn, pnn, one)
		if kbail {
			pt.bail = true
			return pt
		}
		if ran {
			if one {
				stdatomic.add_u64(&g_fa_rowpass_chunks, 1)
			}
			row += rows
			at += rows
			continue
		}
		if one {
			if !fa_rowpass_chunk(ch, p, fp, rows, pg, pcnt, psum, pnn) {
				pt.bail = true
				return pt
			}
			stdatomic.add_u64(&g_fa_rowpass_chunks, 1)
			row += rows
			at += rows
			continue
		}
		for i in 0 .. rows {
			unsafe {
				pcnt[pg[i]]++
			}
		}
		// the int sums, each prefix checked against the prefix extremes
		for ci in 0 .. nc {
			if !fp.isum[ci] {
				continue
			}
			c := ch.col(p.exprs[fp.cols[ci]].field)
			nul := fp.nul[ci]
			imean := fp.imean[ci]
			for i in 0 .. rows {
				if nul && !c.valid_at(i) {
					continue
				}
				x := unsafe { pg[i] } * nc + ci
				v := c.int_value(i)
				if imean && (v > fa_exact_max || v < -fa_exact_max) {
					pt.bail = true
					return pt
				}
				unsafe {
					pnn[x]++
				}
				s := checked_add_i64(unsafe { psum[x] }, v) or {
					pt.bail = true
					return pt
				}
				unsafe {
					psum[x] = s
					if s > pmx[x] {
						pmx[x] = s
					}
					if s < pmn[x] {
						pmn[x] = s
					}
				}
			}
		}
		row += rows
		at += rows
	}
	if scanned > 0 {
		allocs += fa_ptrs_moved(ptrs, fa_scan_ptrs(&pt, segcnt, dmap, imap.m, pmap))
	}
	if dix {
		// the arrays were sized for dcap groups: their lengths are the groups opened
		n := pt.tab.n
		unsafe {
			pt.tab.codes.len = n
			pt.first.len = n
			pt.counts.len = n
			pt.sum.len = n * nc
			pt.pmax.len = n * nc
			pt.pmin.len = n * nc
			pt.nn.len = n * nc
		}
		stdatomic.add_u64(&g_fa_scan_direct_groups, n)
	}
	return pt
}

// FaGroups is the merged groups: first-appearance order, each range's local group mapped.
struct FaGroups {
mut:
	n      int
	first  []int
	counts []int
	// dkeys: a dense grouping's int key by group (fa_dense_groups), else empty
	dkeys []i64
	gmaps  [][]int
	isum   []i64 // per (group, read column)
	inn    []int // per (group, read column): the cells an isum column's fold read
	offs   []int // the layout: group g's values at offs[g] .. offs[g+1]
	// the one part's scan sums of fp.fsc's columns (FaPart.fsum / fmean; its groups are the
	// merged groups), read by fa_fold_range
	fsum  []FBlockSums
	fmean [][]f64
	// ord_ident: the answer's groups are the groups in their own order (nothing after the
	// group-by drops or reorders one) and no order array was made — fa_int_to_map's promise from
	// its caller when it is handed an empty order (cx-core-code#309 piece 105)
	ord_ident bool
}

// FaLayout is one laid-out read column: its values per group in row order.
struct FaLayout {
mut:
	ints []i64
	flts []f64
	ok   []bool // a column with null cells: the slot's cell is not null
	// the segment route (fa_seg_ok): group g's cells are its pieces soff[g] .. soff[g + 1] — piece k
	// is sn[k] cells from sp[k], one a chunk that holds a row of the group, in row order (no ints,
	// flts, ok)
	soff []int
	sp   []voidptr
	sn   []int
	// slice 4c (seg_claim): the claimed segment route's chunk table (no soff, sp, sn) and this
	// column's place among the laid-out columns
	cl &FaSegClaim = unsafe { nil }
	cj int
}

// FaSegClaim is slice 4c's claimed segment route (https://github.com/cx-home/cx-core-code/issues/270, H2O g4 at all
// cores): the scan's workers claim chunks from `next` (fa_scan) — chunk c's laid-out cells in its
// claiming worker owner[c]'s own buffer (bufs[owner[c]], the worker's FaPart.segbuf) at off[c] (a
// column after another, each by local group, in row order within one; slice 4c-b: no buffer the
// workers share), its local groups' offsets in tab[c * w ..] (ng[c] + 1 of them, the last its
// rows); lmap[g * t + w] is merged group g's local group in worker w (-1: none); the fold's
// workers claim blocks of 4 groups from `fnext` (fa_fold_claim).
@[heap]
struct FaSegClaim {
mut:
	next  u64
	fnext u64
	nch   int
	rev   bool
	dlo   i64
	span  int
	dcap  int
	w     int
	nl    int
	t     int
	bufs  []voidptr
	off   []i64
	tab   []int
	owner []int
	ng    []int
	lmap  []int
	pst   &int // the list's chunk starts (l.starts)
}

// fa_seg_claim_tab_max — a chunk table of more cells (chunks * (groups + 1)) keeps the dealt ranges
const fa_seg_claim_tab_max = 1 << 22

// fa_seg_claim_new answers the claimed segment route's state for plan `fp` over `l` on t workers,
// or nil (the ranges dealt, as before): the segment route with a one-part int key whose chunks'
// sealed bounds span fewer than fa_direct_span(rows) values (fa_scan's key read at its value), the chunk
// table sized once, here, from scratch `scr` (the cells: each worker's own buffer, fa_scan).
fn fa_seg_claim_new(l &cx.ShapedRecordList, fp &FaPlan, t int, mut scr FaScratch) &FaSegClaim {
	nch := l.chunks.len
	if fa_seg_claim_env_off || g_fa_seg_claim_off || !fp.lay.any(it) || !fa_seg_ok(fp) || nch == 0
		|| fp.fsc.len > 0 || fp.parts.len != 1 || fp.kdict[0] || fp.ktext[0] || fp.pack || fp.runs
		|| fa_scan_direct_env_off || g_fa_scan_direct_off {
		return unsafe { nil }
	}
	total := l.starts[nch]
	if total <= 0 {
		return unsafe { nil }
	}
	lo, span := fa_int_chunks_span(l, fp.parts[0], 0, nch, fa_direct_span(total))
	if span <= 0 {
		return unsafe { nil }
	}
	dcap := if span < total { span } else { total }
	if i64(nch) * i64(dcap + 1) > fa_seg_claim_tab_max {
		return unsafe { nil }
	}
	mut nl := 0
	for ci in 0 .. fp.cols.len {
		if fp.lay[ci] {
			nl++
		}
	}
	return &FaSegClaim{
		nch:   nch
		rev:   g_fa_seg_claim_rev
		dlo:   lo
		span:  span
		dcap:  dcap
		w:     dcap + 1
		nl:    nl
		t:     t
		bufs:  []voidptr{len: t, init: unsafe { nil }}
		off:   []i64{len: nch}
		tab:   fa_scratch[int](mut scr, nch * (dcap + 1))
		owner: []int{len: nch}
		ng:    []int{len: nch}
		pst:   unsafe { &int(l.starts.data) }
	}
}

// fa_place writes the rows of chunks [c_lo, c_hi) (a worker's range, local groups `pt.gid`) of
// every laid-out column into their groups' slots: local group lg's next slot starts at start[lg].
fn fa_place(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, pt &FaPart, start []int, c_lo int, c_hi int, lays []&FaLayout) {
	if fa_place_joint(fp) {
		// one walk: a row's group and the group's next slot are read once, and every laid-out
		// column's cell is written at that slot (the layouts share the groups' offsets)
		mut cis := []int{}
		for ci in 0 .. fp.cols.len {
			if fp.lay[ci] {
				cis << ci
			}
		}
		nl := cis.len
		all_flt := cis.all(fp.flt[it])
		all_int := cis.all(!fp.flt[it])
		mut cur := start.clone()
		pcur := unsafe { &int(cur.data) }
		pgid := unsafe { &int(pt.gid.data) }
		mut cs := []&cx.Column{cap: nl}
		mut at := 0
		for chi in c_lo .. c_hi {
			ch := l.chunks[chi]
			rows := ch.rows
			cs.clear()
			for ci in cis {
				cs << ch.col(p.exprs[fp.cols[ci]].field)
			}
			if all_flt && nl == 2 {
				c0 := cs[0]
				c1 := cs[1]
				p0 := unsafe { &f64(lays[cis[0]].flts.data) }
				p1 := unsafe { &f64(lays[cis[1]].flts.data) }
				for i in 0 .. rows {
					unsafe {
						lg := pgid[at + i]
						x := pcur[lg]
						pcur[lg] = x + 1
						p0[x] = c0.float_value(i)
						p1[x] = c1.float_value(i)
					}
				}
			} else if all_flt && nl == 3 {
				c0 := cs[0]
				c1 := cs[1]
				c2 := cs[2]
				p0 := unsafe { &f64(lays[cis[0]].flts.data) }
				p1 := unsafe { &f64(lays[cis[1]].flts.data) }
				p2 := unsafe { &f64(lays[cis[2]].flts.data) }
				for i in 0 .. rows {
					unsafe {
						lg := pgid[at + i]
						x := pcur[lg]
						pcur[lg] = x + 1
						p0[x] = c0.float_value(i)
						p1[x] = c1.float_value(i)
						p2[x] = c2.float_value(i)
					}
				}
			} else if all_int && nl == 2 {
				c0 := cs[0]
				c1 := cs[1]
				p0 := unsafe { &i64(lays[cis[0]].ints.data) }
				p1 := unsafe { &i64(lays[cis[1]].ints.data) }
				for i in 0 .. rows {
					unsafe {
						lg := pgid[at + i]
						x := pcur[lg]
						pcur[lg] = x + 1
						p0[x] = c0.int_value(i)
						p1[x] = c1.int_value(i)
					}
				}
			} else {
				for i in 0 .. rows {
					unsafe {
						lg := pgid[at + i]
						x := pcur[lg]
						pcur[lg] = x + 1
						for j in 0 .. nl {
							ly := lays[cis[j]]
							if fp.flt[cis[j]] {
								(&f64(ly.flts.data))[x] = cs[j].float_value(i)
							} else {
								(&i64(ly.ints.data))[x] = cs[j].int_value(i)
							}
						}
					}
				}
			}
			at += rows
		}
		return
	}
	for ci in 0 .. fp.cols.len {
		if !fp.lay[ci] {
			continue
		}
		mut cur := start.clone()
		pcur := unsafe { &int(cur.data) }
		pgid := unsafe { &int(pt.gid.data) }
		ly := lays[ci]
		pf := unsafe { &f64(ly.flts.data) }
		pi := unsafe { &i64(ly.ints.data) }
		po := unsafe { &bool(ly.ok.data) }
		mut at := 0
		for chi in c_lo .. c_hi {
			ch := l.chunks[chi]
			rows := ch.rows
			c := ch.col(p.exprs[fp.cols[ci]].field)
			if fp.nul[ci] {
				// a column with null cells (every reader skips them): the value and whether it is one
				for i in 0 .. rows {
					lg := unsafe { pgid[at + i] }
					x := unsafe { pcur[lg] }
					unsafe {
						if fp.flt[ci] {
							pf[x] = c.float_value(i)
						} else {
							pi[x] = c.int_value(i)
						}
						po[x] = c.valid_at(i)
					}
					unsafe {
						pcur[lg]++
					}
				}
			} else if fp.flt[ci] {
				for i in 0 .. rows {
					lg := unsafe { pgid[at + i] }
					unsafe {
						pf[pcur[lg]] = c.float_value(i)
					}
					unsafe {
						pcur[lg]++
					}
				}
			} else {
				for i in 0 .. rows {
					lg := unsafe { pgid[at + i] }
					unsafe {
						pi[pcur[lg]] = c.int_value(i)
					}
					unsafe {
						pcur[lg]++
					}
				}
			}
			at += rows
		}
	}
}

// https://github.com/cx-home/cx-core-code/issues/339 piece P8 (K1): at one worker a grouping whose
// laid-out columns are read only by [$math:correlation] walks the part's rows twice (fa_corr_walk) —
// the fold's two passes in the same row order — and lays out no column. g_fa_corr_walk counts the
// groupings it answered (fused_agg_corr_walk_test.v); fa_corr_walk_env_off (CX_FA_CORRWALK=0) and
// g_fa_corr_walk_off (a test's): the layout and the fold, as before.
__global g_fa_corr_walk = u64(0)
__global g_fa_corr_walk_off = false

const fa_corr_walk_env_off = os.getenv('CX_FA_CORRWALK') == '0'

// fa_corr_walk_ok answers whether one part `pt` of plan `fp` (t == 1, no claimed route, no key in
// order) answers its correlations by fa_corr_walk: switch on, every laid-out column has no null
// cell and is read only by [$math:correlation] outputs, and the scan wrote each row's local group.
fn fa_corr_walk_ok(fp &FaPlan, pt &FaPart) bool {
	if fa_corr_walk_env_off || g_fa_corr_walk_off || fp.runs || pt.gid.len == 0 {
		return false
	}
	mut any := false
	for ci in 0 .. fp.cols.len {
		if fp.lay[ci] && fp.nul[ci] {
			return false
		}
	}
	for o in fp.outs {
		if o.op == .corr {
			any = true
			continue
		}
		if o.op in [.key, .nth, .kcast, .count, .alias, .post, .arith] {
			continue
		}
		if fp.lay[o.col] {
			return false
		}
	}
	return any
}

// fa_corr_walk answers every [$math:correlation] output of one part `pt` over chunks [0, nch) of
// `l` into `answers` and marks it in `done` (fa_fold_range skips it): pass 1 adds each group's two
// sums in row order — the fold's sx and sy, cell by cell in the same order — pass 2, with the
// means sx / n and sy / n, adds the co-moments cov, vx and vy per group in row order. Each sum is
// the fold's left fold over the group's cells in row order, the same expressions, so the bits are
// the fold's (fa_fold .corr); no layout is written or read.
fn fa_corr_walk(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, pt &FaPart, g &FaGroups, answers []&FaAnswer, mut done []bool) {
	ng := pt.tab.n
	gm := g.gmaps[0]
	pgid := unsafe { &int(pt.gid.data) }
	nch := l.chunks.len
	for oi, o in fp.outs {
		if o.op != .corr {
			continue
		}
		flt := fp.flt[o.col]
		flt2 := fp.flt[o.col2]
		f1 := p.exprs[fp.cols[o.col]].field
		f2 := p.exprs[fp.cols[o.col2]].field
		mut sx := []f64{len: ng}
		mut sy := []f64{len: ng}
		psx := unsafe { &f64(sx.data) }
		psy := unsafe { &f64(sy.data) }
		mut at := 0
		for chi in 0 .. nch {
			ch := l.chunks[chi]
			rows := ch.rows
			c1 := ch.col(f1)
			c2 := ch.col(f2)
			for i in 0 .. rows {
				unsafe {
					lg := pgid[at + i]
					psx[lg] += if flt { c1.float_value(i) } else { f64(c1.int_value(i)) }
					psy[lg] += if flt2 { c2.float_value(i) } else { f64(c2.int_value(i)) }
				}
			}
			at += rows
		}
		// the means, then the co-moments (sx and sy reused for them)
		for lg in 0 .. ng {
			n := f64(pt.counts[lg])
			unsafe {
				psx[lg] = psx[lg] / n
				psy[lg] = psy[lg] / n
			}
		}
		mut cov := []f64{len: ng}
		mut vx := []f64{len: ng}
		mut vy := []f64{len: ng}
		pcov := unsafe { &f64(cov.data) }
		pvx := unsafe { &f64(vx.data) }
		pvy := unsafe { &f64(vy.data) }
		at = 0
		for chi in 0 .. nch {
			ch := l.chunks[chi]
			rows := ch.rows
			c1 := ch.col(f1)
			c2 := ch.col(f2)
			for i in 0 .. rows {
				unsafe {
					lg := pgid[at + i]
					dx := (if flt { c1.float_value(i) } else { f64(c1.int_value(i)) }) - psx[lg]
					dy := (if flt2 { c2.float_value(i) } else { f64(c2.int_value(i)) }) - psy[lg]
					pcov[lg] += dx * dy
					pvx[lg] += dx * dx
					pvy[lg] += dy * dy
				}
			}
			at += rows
		}
		mut a := answers[oi]
		for lg in 0 .. ng {
			a.flts[gm[lg]] = cov[lg] / math.sqrt(vx[lg] * vy[lg])
		}
		done[oi] = true
	}
	g_fa_corr_walk++
}

// https://github.com/cx-home/cx-core-code/issues/270 (H2O g4 at all cores): a chunk-range grouping whose laid-out
// columns are floats with no null cell, read only by [$math:mean] and [$sum], takes the segment
// route: the scan counting-sorts each chunk's cells by local group into the chunk's block (FaPart.segbuf) and the
// fold walks a group's segments range by range (fa_seg_lays) — the group's cells in row order, the
// same left fold and the same SUM-270 blocks as over the layout, with no placing pass and no
// row-to-group array over the range (x86 phases at 8 workers: the layout 12 of g4's 37 ms).
// g_fa_seg_runs counts the groupings it answered (fused_agg_seg_test.v); fa_seg_env_off
// (CX_FUSED_SEG=0) and g_fa_seg_off (a test's): the layout, as before.
__global g_fa_seg_runs = u64(0)
__global g_fa_seg_off = false

// https://github.com/cx-home/cx-core-code/issues/339 S5 (H2O g5 at one core: the float column's
// layout, placing and fold 12.2 % of the query): on ONE part (one worker, no claim, not a key in
// order) a float column with no null cell read only by [$sum] and [$math:mean] is summed in the
// scan — each row's cell added to its group's FBlockSums (RULING SUM-270 (a)'s blocks of 65,536 of
// the group's cells, sum_blocks.v) and to its left fold from 0.0 for a mean, in row order as each
// chunk's rows find their groups — not laid out, placed and folded after it. The same cells in the
// same order through the same additions: the same bits. g_fa_scan_fsums counts the columns so
// summed (fused_agg_fsum_scan_test.v); fa_fsum_env_off (CX_FA_FSUM=0) and g_fa_fsum_off (a
// test's): the layout, as before.
__global g_fa_scan_fsums = u64(0)
__global g_fa_fsum_off = false

const fa_fsum_env_off = os.getenv('CX_FA_FSUM') == '0'

// fa_fsum_plan marks plan `fp`'s read columns the one part's scan sums (fp.fsc, above) and lays
// them out no more; it answers whether it marked one. Its caller asks only for one part.
fn fa_fsum_plan(mut fp FaPlan) bool {
	if fa_fsum_env_off || g_fa_fsum_off || fp.runs {
		return false
	}
	nc := fp.cols.len
	mut fsc := []bool{len: nc}
	mut any := false
	for ci in 0 .. nc {
		if !fp.lay[ci] || !fp.flt[ci] || fp.nul[ci] {
			continue
		}
		mut ok := true
		mut read := false
		for o in fp.outs {
			if o.op == .corr && (o.col == ci || o.col2 == ci) {
				ok = false
				break
			}
			if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || o.col != ci {
				continue
			}
			if o.op !in [.sum, .mean] || o.skip {
				ok = false
				break
			}
			read = true
		}
		if ok && read {
			fsc[ci] = true
			any = true
		}
	}
	if !any {
		return false
	}
	for ci in 0 .. nc {
		if fsc[ci] {
			fp.lay[ci] = false
		}
	}
	fp.fsc = fsc
	return true
}

// fa_fsc answers whether the one part's scan sums plan `fp`'s read column `ci` (fp.fsc).
@[inline]
fn fa_fsc(fp &FaPlan, ci int) bool {
	return fp.fsc.len > 0 && fp.fsc[ci]
}

// fa_fsum_reads answers whether a [$sum] and whether a [$math:mean] of plan `fp` read column `ci`.
fn fa_fsum_reads(fp &FaPlan, ci int) (bool, bool) {
	mut sum := false
	mut mean := false
	for o in fp.outs {
		if o.col != ci || o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] {
			continue
		}
		if o.op == .sum {
			sum = true
		} else if o.op == .mean {
			mean = true
		}
	}
	return sum, mean
}

// fa_fsum_room makes part `pt`'s scan sums at least `n` groups long — grown to twice their length
// or more, the new groups' cells 0 (a group's sums start from 0.0, its block count from 0). A
// column's blocked sums are kept when a [$sum] reads it, its left fold when a mean does.
fn fa_fsum_room(mut pt FaPart, fp &FaPlan, n int) {
	nc := fp.cols.len
	if pt.fsum.len < nc {
		pt.fsum = []FBlockSums{len: nc}
		pt.fmean = [][]f64{len: nc}
	}
	for ci in 0 .. nc {
		if !fp.fsc[ci] {
			continue
		}
		sum, mean := fa_fsum_reads(fp, ci)
		have := if sum { pt.fsum[ci].n.len } else { pt.fmean[ci].len }
		if have >= n {
			continue
		}
		mut m := have * 2
		if m < n {
			m = n
		}
		if m < 1024 {
			m = 1024
		}
		if sum {
			s := new_fblock_sums(m)
			if have > 0 {
				unsafe {
					vmemcpy(s.blk.data, pt.fsum[ci].blk.data, have * int(sizeof(f64)))
					vmemcpy(s.tot.data, pt.fsum[ci].tot.data, have * int(sizeof(f64)))
					vmemcpy(s.n.data, pt.fsum[ci].n.data, have * int(sizeof(int)))
				}
			}
			pt.fsum[ci] = s
		}
		if mean {
			mn := []f64{len: m}
			if have > 0 {
				unsafe { vmemcpy(mn.data, pt.fmean[ci].data, have * int(sizeof(f64))) }
			}
			pt.fmean[ci] = mn
		}
	}
}

// fa_fsum_chunk adds chunk `ch`'s cells of plan `fp`'s scan-summed columns to part `pt`'s sums,
// row by row in row order (pg: each row's local group; fa_fsum_room made room for every group the
// chunk opened).
fn fa_fsum_chunk(ch &cx.Chunk, p &FlPlan, fp &FaPlan, rows int, pg &int, mut pt FaPart) {
	for ci in 0 .. fp.cols.len {
		if !fp.fsc[ci] {
			continue
		}
		sum, mean := fa_fsum_reads(fp, ci)
		c := ch.col(p.exprs[fp.cols[ci]].field)
		mut s := unsafe { &pt.fsum[ci] }
		pm := unsafe { &f64(pt.fmean[ci].data) }
		pv := unsafe { &f64(c.values_ptr()) }
		direct := c.kind() == .float64 && c.all_valid() && !isnil(pv)
		if direct && sum && !mean {
			for i in 0 .. rows {
				unsafe { s.add(pg[i], pv[i]) }
			}
			continue
		}
		for i in 0 .. rows {
			unsafe {
				gi := pg[i]
				x := if direct { pv[i] } else { c.float_value(i) }
				if sum {
					s.add(gi, x)
				}
				if mean {
					pm[gi] += x
				}
			}
		}
	}
}

// https://github.com/cx-home/cx-core-code/issues/270 slice 4c (seg_claim, H2O g4 at all cores): on the segment
// route the scan's workers claim chunks from one counter and the fold's workers claim blocks of 4
// groups (fa_seg_claim_ok). g_fa_seg_claims counts the groupings that claimed
// (fused_agg_seg_claim_test.v); fa_seg_claim_env_off (CX_FUSED_SEG_CLAIM=0) and g_fa_seg_claim_off
// (a test's): the ranges and the groups dealt, as before; g_fa_seg_claim_rev (a test's): the
// chunks claimed high to low.
__global g_fa_seg_claims = u64(0)
__global g_fa_seg_claim_off = false
__global g_fa_seg_claim_rev = false
// slice 4c-b (g4): the claimed chunks whose cells were laid into a buffer the workers share (a
// chunk's cells belong in its claiming worker's own buffer; fused_agg_seg_claim_test.v asserts 0)
__global g_fa_seg_claim_shared = u64(0)

const fa_seg_claim_env_off = os.getenv('CX_FUSED_SEG_CLAIM') == '0'

// https://github.com/cx-home/cx-core-code/issues/270 slice 4a (seg_noalloc, H2O g4): what fa_scan's pass over its
// chunks allocates. g_fa_scan_pass_allocs counts the pass's arrays made or grown inside its chunk
// loop (a group's seven arrays, the segment offsets, the chunk's group counts, the key's slot
// maps); g_fa_int_widens the narrow int key's slot maps (FaIntMap) re-made wider; g_fa_scan_warm
// the residency asks (fa_heap_warm: mincore) of the pass's own arrays; g_fa_scan_direct_groups
// the groups a one-part int key opened at its value less its chunks' least bound (fused_agg_seg_test.v).
__global g_fa_scan_pass_allocs = u64(0)
__global g_fa_int_widens = u64(0)
__global g_fa_scan_warm = u64(0)
__global g_fa_scan_direct_groups = u64(0)

// fa_scan_direct_env_off (CX_FUSED_SCAN_DIRECT=0) and g_fa_scan_direct_off (a test's): the narrow
// int key's slot map widened chunk by chunk and the arrays grown a group at a time, as before
__global g_fa_scan_direct_off = false

const fa_scan_direct_env_off = os.getenv('CX_FUSED_SCAN_DIRECT') == '0'

// https://github.com/cx-home/cx-core-code/issues/339 S5b (rowpass): a scan that is the pass's one
// part (no claim; its range is every chunk) folds the counts and every int sum in one walk of a
// chunk's rows with the checked add only — no prefix maxima / minima (only the merge's
// cross-range check reads them, and a one-part merge adds the part's sums to zero); a mean's
// value and prefix are held inside ±2^53 in the walk (the guard the merge read from the prefix
// extremes). g_fa_rowpass_chunks counts the chunks so walked (the V loop's and the kernel's);
// CX_FA_ROWPASS=0 / g_fa_rowpass_off: the walks of before
__global g_fa_rowpass_chunks = u64(0)
__global g_fa_rowpass_off = false

const fa_rowpass_env_name = 'CX_FA_ROWPASS'
const fa_rowpass_env_off = os.getenv(fa_rowpass_env_name) == '0'

// fa_rowpass_ok answers whether a scan over chunks [c_lo, c_hi) is the pass's one part and folds an
// int sum: the one-part merge adds its sums to zero, so the prefix extremes are never read
fn fa_rowpass_ok(l &cx.ShapedRecordList, fp &FaPlan, c_lo int, c_hi int, claim bool) bool {
	return !claim && c_lo == 0 && c_hi == l.chunks.len && !fa_rowpass_env_off && !g_fa_rowpass_off
		&& fp.isum.any(it)
}

// FaRpCol is one folded int column of a one-part row walk: its column, its index among the plan's
// read columns, whether a cell can be null and whether a mean reads it
struct FaRpCol {
	c     &cx.Column = unsafe { nil }
	ci    int
	nul   bool
	imean bool
}

// fa_rowpass_chunk folds one chunk's rows into their groups' counts and int sums in one walk:
// each row's count, then each folded column's checked add in row order (the V loop's left fold,
// without the prefix extremes); a mean's value or prefix past ±2^53, or an overflow, answers
// false (the pass leaves the comprehension, as the merge's check did)
fn fa_rowpass_chunk(ch &cx.Chunk, p &FlPlan, fp &FaPlan, rows int, pg &int, pcnt &int, psum &i64, pnn &int) bool {
	nc := fp.cols.len
	mut cs := []FaRpCol{cap: nc}
	for ci in 0 .. nc {
		if fp.isum[ci] {
			cs << FaRpCol{
				c:     ch.col(p.exprs[fp.cols[ci]].field)
				ci:    ci
				nul:   fp.nul[ci]
				imean: fp.imean[ci]
			}
		}
	}
	for i in 0 .. rows {
		g := unsafe { pg[i] }
		unsafe {
			pcnt[g]++
		}
		for r in cs {
			if r.nul && !r.c.valid_at(i) {
				continue
			}
			v := r.c.int_value(i)
			x := g * nc + r.ci
			s := checked_add_i64(unsafe { psum[x] }, v) or { return false }
			if r.imean && (v > fa_exact_max || v < -fa_exact_max || s > fa_exact_max
				|| s < -fa_exact_max) {
				return false
			}
			unsafe {
				psum[x] = s
				pnn[x]++
			}
		}
	}
	return true
}

// fa_phases_on (CX_FA_PHASES=1): a measurement's phase split of a chunk-range grouping on stderr —
// 'FA-SCAN scan= lay= merge= seglays= fold= total=' in ms (lay: the scan's segment writes, the
// workers' mean); g_fa_ph_lay_ns sums the workers' segment-write ns (https://github.com/cx-home/cx-core-code/issues/270 slice 4a)
const fa_phases_on = os.getenv('CX_FA_PHASES') == '1'

__global g_fa_ph_lay_ns = u64(0)

const fa_seg_env_off = os.getenv('CX_FUSED_SEG') == '0'

// fa_seg_ok answers whether plan `fp` takes the segment route (above): set by its caller from
// fa_seg_plan and the groups' estimate.
fn fa_seg_ok(fp &FaPlan) bool {
	return fp.seg && !fp.runs
}

// fa_seg_plan answers whether plan `fp`'s shape takes the segment route.
fn fa_seg_plan(fp &FaPlan) bool {
	if fa_seg_env_off || g_fa_seg_off || fp.runs {
		return false
	}
	mut any := false
	for ci in 0 .. fp.cols.len {
		if !fp.lay[ci] {
			continue
		}
		if !fp.flt[ci] || fp.nul[ci] {
			return false
		}
		any = true
	}
	if !any {
		return false
	}
	for o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] {
			continue
		}
		if o.op == .corr {
			if fp.lay[o.col] || fp.lay[o.col2] {
				return false
			}
			continue
		}
		if fp.lay[o.col] && (o.skip || o.op !in [.mean, .sum]) {
			return false
		}
	}
	return true
}

// fa_seg_lays answers each read column's layout on the segment route: a laid-out column's pieces
// a group — the ranges (parts) in order, each range's chunks in order — so a group's pieces hold
// its cells in row order.
fn fa_seg_lays(fp &FaPlan, g &FaGroups, parts []FaPart) []&FaLayout {
	nc := fp.cols.len
	mut nl := 0
	mut jof := []int{len: nc, init: -1}
	for ci in 0 .. nc {
		if fp.lay[ci] {
			jof[ci] = nl
			nl++
		}
	}
	mut lays := []&FaLayout{cap: nc}
	for ci in 0 .. nc {
		mut ly := &FaLayout{}
		j := jof[ci]
		if j >= 0 {
			ly.soff = []int{len: g.n + 1}
			for pi, pt in parts {
				gm := g.gmaps[pi]
				for c in 0 .. pt.segs0.len {
					o0 := pt.segs0[c]
					for lg in 0 .. pt.segng[c] {
						if pt.sego[o0 + lg + 1] > pt.sego[o0 + lg] {
							ly.soff[gm[lg] + 1]++
						}
					}
				}
			}
			for gi in 0 .. g.n {
				ly.soff[gi + 1] += ly.soff[gi]
			}
			total := ly.soff[g.n]
			ly.sp = []voidptr{len: total, init: unsafe { nil }}
			ly.sn = []int{len: total}
			mut fill := ly.soff[..g.n].clone()
			for pi, pt in parts {
				gm := g.gmaps[pi]
				mut row := 0
				for c in 0 .. pt.segs0.len {
					o0 := pt.segs0[c]
					ng := pt.segng[c]
					rows := pt.sego[o0 + ng]
					for lg in 0 .. ng {
						a := pt.sego[o0 + lg]
						z := pt.sego[o0 + lg + 1]
						if z > a {
							gi := gm[lg]
							ly.sp[fill[gi]] = unsafe { &f64(pt.segbuf.data) + row * nl + j * rows + a }
							ly.sn[fill[gi]] = z - a
							fill[gi]++
						}
					}
					row += rows
				}
			}
		}
		lays << ly
	}
	return lays
}

// fa_place_joint answers whether the placing pass writes its laid-out columns in one walk over
// the rows: more than one column is laid out and none has null cells.
fn fa_place_joint(fp &FaPlan) bool {
	mut n := 0
	for ci in 0 .. fp.cols.len {
		if fp.lay[ci] {
			if fp.nul[ci] {
				return false
			}
			n++
		}
	}
	return n > 1
}

// FaAnswer is one computed field's column values for a range of groups.
struct FaAnswer {
mut:
	ints []i64
	flts []f64
	lens []int // top: each group's count of values (at g * take)
	// $sum, $min, $max over a column with null cells (cx-core-code#263): each group's answer is
	// null — the group's non-null count is 0 — else empty
	nul  []bool
	flt  bool
	bail bool
}

// fa_median_small — a range of fewer values is ordered by insertion
const fa_median_small = 12

// fa_median is the median of vs[..n] (n > 0; no NaN, no signed zero), reordering vs: the value a
// sort would leave at n / 2, and for an even n its mean with the one before it — found by
// selection (the range holding the middle narrowed around a median-of-three pivot, a short range
// ordered by insertion), not by sorting the whole group. A range that does not narrow in
// fa_median_rounds(n) rounds is sorted instead, so no input costs more than a sort and a walk.
fn fa_median(mut vs []f64, n int) f64 {
	k := n / 2
	p := unsafe { &f64(vs.data) }
	mut lo := 0
	mut hi := n - 1
	mut rounds := 0
	max_rounds := fa_median_rounds(n)
	for hi - lo >= fa_median_small {
		if rounds >= max_rounds {
			mut rest := vs[lo..hi + 1].clone()
			rest.sort()
			for i in 0 .. rest.len {
				unsafe {
					p[lo + i] = rest[i]
				}
			}
			lo = hi
			break
		}
		rounds++
		// the pivot: the median of the range's first, middle and last values
		mid := lo + (hi - lo) / 2
		unsafe {
			if p[mid] < p[lo] {
				t := p[mid]
				p[mid] = p[lo]
				p[lo] = t
			}
			if p[hi] < p[lo] {
				t := p[hi]
				p[hi] = p[lo]
				p[lo] = t
			}
			if p[hi] < p[mid] {
				t := p[hi]
				p[hi] = p[mid]
				p[mid] = t
			}
		}
		pivot := unsafe { p[mid] }
		mut i := lo
		mut j := hi
		for i <= j {
			for unsafe { p[i] } < pivot {
				i++
			}
			for unsafe { p[j] } > pivot {
				j--
			}
			if i <= j {
				unsafe {
					t := p[i]
					p[i] = p[j]
					p[j] = t
				}
				i++
				j--
			}
		}
		// [lo, j] <= pivot, (j, i) == pivot, [i, hi] >= pivot
		if k <= j {
			hi = j
		} else if k >= i {
			lo = i
		} else {
			lo = k
			hi = k
			break
		}
	}
	for i in lo + 1 .. hi + 1 {
		v := unsafe { p[i] }
		mut j := i
		for j > lo && unsafe { p[j - 1] } > v {
			unsafe {
				p[j] = p[j - 1]
			}
			j--
		}
		unsafe {
			p[j] = v
		}
	}
	upper := unsafe { p[k] }
	if n % 2 == 1 {
		return upper
	}
	// every value before k is at most p[k]: the one a sort leaves at k - 1 is their greatest
	mut lower := unsafe { p[0] }
	for i in 1 .. k {
		v := unsafe { p[i] }
		if v > lower {
			lower = v
		}
	}
	return (lower + upper) / 2.0
}

// fa_median_rounds is the rounds fa_median narrows a range of n values before it sorts what is
// left: four for each doubling of n, and eight.
fn fa_median_rounds(n int) int {
	mut r := 8
	mut m := n
	for m > 1 {
		r += 4
		m >>= 1
	}
	return r
}

// fa_fold computes output `o` for groups [glo, ghi) into `ans` (allocated for every group).
fn fa_fold(o FaOut, fp &FaPlan, g &FaGroups, lays []&FaLayout, glo int, ghi int, mut ans FaAnswer) {
	ci := o.col
	flt := fp.flt[ci]
	ly := lays[ci]
	mut med := []f64{}
	mut dis := []i64{} // ndistinct: the copy a large group sorts
	mut nmed := u64(0)
	defer {
		if nmed > 0 {
			C.atomic_fetch_add_u64(voidptr(&g_fa_median_selects), nmed)
		}
	}
	if !isnil(ly.cl) {
		// slice 4c: the claimed segment route's chunk table, 4 groups at a time
		fa_fold_claim(o, ly, g, glo, ghi, mut ans)
		return
	}
	for gi in glo .. ghi {
		if ly.soff.len > 0 {
			// the segment route (fa_seg_ok): the group's cells segment by segment, in row order —
			// the folds below over the same cells in the same order
			s0 := ly.soff[gi]
			s1 := ly.soff[gi + 1]
			match o.op {
				.mean {
					mut s := 0.0
					for k in s0 .. s1 {
						ps := unsafe { &f64(ly.sp[k]) }
						for x in 0 .. ly.sn[k] {
							s += unsafe { ps[x] }
						}
					}
					ans.flts[gi] = s / f64(g.counts[gi])
				}
				.sum {
					// RULING SUM-270 (a): fixed blocks of 65,536 of the group's cells in row order
					mut s := FBlockSum{}
					mut ix := 0
					for k in s0 .. s1 {
						ps := unsafe { &f64(ly.sp[k]) }
						for x in 0 .. ly.sn[k] {
							s.add(ix, unsafe { ps[x] })
							ix++
						}
					}
					ans.flts[gi] = s.sum()
				}
				else {
					ans.bail = true
					return
				}
			}
			continue
		}
		a := g.offs[gi]
		z := g.offs[gi + 1]
		n := z - a
		match o.op {
			.mean {
				mut s := 0.0
				if ly.ok.len > 0 {
					// {nulls: :skip}: the left fold over the cells that are not null, in row
					// order; a group of nulls only is left to the walker's math-mean of ()
					mut k := 0
					for x in a .. z {
						if ly.ok[x] {
							s += if flt { ly.flts[x] } else { f64(ly.ints[x]) }
							k++
						}
					}
					if k == 0 {
						ans.bail = true
						return
					}
					ans.flts[gi] = s / f64(k)
					continue
				}
				if flt {
					for x in a .. z {
						s += ly.flts[x]
					}
				} else {
					for x in a .. z {
						s += f64(ly.ints[x])
					}
				}
				ans.flts[gi] = s / f64(n)
			}
			.stddev {
				mut s := 0.0
				if flt {
					for x in a .. z {
						s += ly.flts[x]
					}
				} else {
					for x in a .. z {
						s += f64(ly.ints[x])
					}
				}
				m := s / f64(n)
				// each squared deviation rounded before it is added, as $math:stddev adds it
				// (math_variance): `acc += d * d` is one C expression the compiler may contract
				// into a fused multiply-add, a different rounding (cx-core-code#210)
				mut acc := 0.0
				if flt {
					for x in a .. z {
						d := ly.flts[x] - m
						sq := d * d
						acc += sq
					}
				} else {
					for x in a .. z {
						d := f64(ly.ints[x]) - m
						sq := d * d
						acc += sq
					}
				}
				ans.flts[gi] = math.sqrt(acc / f64(n - 1))
			}
			.sum {
				if ly.ok.len > 0 {
					// a column with null cells: the left fold over the cells that are not null, in
					// row order; a group of nulls only answers null (cx-core-code#263)
					mut k := 0
					if flt {
						// RULING SUM-270 (a): fixed blocks of 65,536 by the cell's index among the
						// group's cells that are not null (sum_blocks.v)
						mut s := FBlockSum{}
						for x in a .. z {
							if ly.ok[x] {
								s.add(k, ly.flts[x])
								k++
							}
						}
						ans.flts[gi] = s.sum()
					} else {
						mut s := i64(0)
						for x in a .. z {
							if ly.ok[x] {
								s = checked_add_i64(s, ly.ints[x]) or {
									ans.bail = true
									return
								}
								k++
							}
						}
						ans.ints[gi] = s
					}
					ans.nul[gi] = k == 0
					continue
				}
				if flt {
					// a float column's sum: RULING SUM-270 (a) — fixed blocks of 65,536 of the
					// group's rows in row order, each from 0.0, their sums added in order
					mut s := 0.0
					mut b := a
					for b < z {
						e := if z - b > sum_block_rows { b + sum_block_rows } else { z }
						mut bs := 0.0
						for x in b .. e {
							bs += ly.flts[x]
						}
						s += bs
						b = e
					}
					ans.flts[gi] = s
				} else {
					// an int column another aggregate also reads: the checked left fold
					mut s := i64(0)
					for x in a .. z {
						s = checked_add_i64(s, ly.ints[x]) or {
							ans.bail = true
							return
						}
					}
					ans.ints[gi] = s
				}
			}
			.median {
				// a float column: a NaN or a signed zero makes the walker's order its sort's. The
				// middle value (or the two) is found by selection in a copy the groups reuse — the
				// values a whole sort would leave there, without the sort (fa_median)
				if n > med.len {
					med = []f64{len: n + n / 2}
				}
				pm := unsafe { &f64(med.data) }
				pv := unsafe { &f64(ly.flts.data) + a }
				for x in 0 .. n {
					v := unsafe { pv[x] }
					if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
						ans.bail = true
						return
					}
					unsafe {
						pm[x] = v
					}
				}
				ans.flts[gi] = fa_median(mut med, n)
				nmed++
			}
			.top {
				// the first `take` of the group's values in the order: a stable insertion into
				// the kept run (equal values are the same value; a NaN or a signed zero, whose
				// place is the walker's sort's, leaves the comprehension to the grouped pass)
				t := o.take
				base := gi * t
				mut m := 0
				for x in a .. z {
					if flt {
						v := ly.flts[x]
						if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
							ans.bail = true
							return
						}
						mut at := m
						for at > 0 && (if o.desc { v > ans.flts[base + at - 1] } else { v < ans.flts[base + at - 1] }) {
							at--
						}
						if at >= t {
							continue
						}
						mut q := if m < t { m } else { t - 1 }
						for q > at {
							ans.flts[base + q] = ans.flts[base + q - 1]
							q--
						}
						ans.flts[base + at] = v
					} else {
						v := ly.ints[x]
						mut at := m
						for at > 0 && (if o.desc { v > ans.ints[base + at - 1] } else { v < ans.ints[base + at - 1] }) {
							at--
						}
						if at >= t {
							continue
						}
						mut q := if m < t { m } else { t - 1 }
						for q > at {
							ans.ints[base + q] = ans.ints[base + q - 1]
							q--
						}
						ans.ints[base + at] = v
					}
					if m < t {
						m++
					}
				}
				ans.lens[gi] = m
			}
			.corr {
				// math-correlation: the two means (left sums over the count), then the
				// co-moments in row order
				ly2 := lays[o.col2]
				flt2 := fp.flt[o.col2]
				mut sx := 0.0
				mut sy := 0.0
				for x in a .. z {
					sx += if flt { ly.flts[x] } else { f64(ly.ints[x]) }
				}
				for x in a .. z {
					sy += if flt2 { ly2.flts[x] } else { f64(ly2.ints[x]) }
				}
				mx := sx / f64(n)
				my := sy / f64(n)
				mut cov := 0.0
				mut vx := 0.0
				mut vy := 0.0
				for x in a .. z {
					dx := (if flt { ly.flts[x] } else { f64(ly.ints[x]) }) - mx
					dy := (if flt2 { ly2.flts[x] } else { f64(ly2.ints[x]) }) - my
					cov += dx * dy
					vx += dx * dx
					vy += dy * dy
				}
				ans.flts[gi] = cov / math.sqrt(vx * vy)
			}
			.max, .min {
				if ly.ok.len > 0 {
					// a column with null cells: the extreme of the cells that are not null; a
					// group of nulls only answers null (cx-core-code#263)
					mut k := 0
					if flt {
						mut best := 0.0
						for x in a .. z {
							if !ly.ok[x] {
								continue
							}
							v := ly.flts[x]
							if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
								ans.bail = true
								return
							}
							if k == 0 || (o.op == .max && v > best) || (o.op == .min && v < best) {
								best = v
							}
							k++
						}
						ans.flts[gi] = best
					} else {
						mut best := i64(0)
						for x in a .. z {
							if !ly.ok[x] {
								continue
							}
							v := ly.ints[x]
							if k == 0 || (o.op == .max && v > best) || (o.op == .min && v < best) {
								best = v
							}
							k++
						}
						ans.ints[gi] = best
					}
					ans.nul[gi] = k == 0
					continue
				}
				if flt {
					mut best := ly.flts[a]
					for x in a .. z {
						v := ly.flts[x]
						if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
							ans.bail = true
							return
						}
						if (o.op == .max && v > best) || (o.op == .min && v < best) {
							best = v
						}
					}
					ans.flts[gi] = best
				} else {
					mut best := ly.ints[a]
					for x in a .. z {
						v := ly.ints[x]
						if (o.op == .max && v > best) || (o.op == .min && v < best) {
							best = v
						}
					}
					ans.ints[gi] = best
				}
			}
			.ndistinct {
				// the group's distinct ints: a few compared pairwise, more sorted in a copy the groups
				// reuse and counted by runs
				if n <= 16 {
					mut k := 0
					for x in a .. z {
						v := ly.ints[x]
						mut seen := false
						for y in a .. x {
							if ly.ints[y] == v {
								seen = true
								break
							}
						}
						if !seen {
							k++
						}
					}
					ans.ints[gi] = k
				} else {
					if n > dis.len {
						dis = []i64{len: n + n / 2}
					}
					for x in 0 .. n {
						dis[x] = ly.ints[a + x]
					}
					mut s := dis[..n]
					s.sort()
					mut k := 1
					for x in 1 .. n {
						if s[x] != s[x - 1] {
							k++
						}
					}
					ans.ints[gi] = k
				}
			}
			else {}
		}
	}
}

// fa_fold_range computes every folded output for groups [glo, ghi).
fn fa_fold_range(fp &FaPlan, g &FaGroups, lays []&FaLayout, glo int, ghi int, answers []&FaAnswer, done []bool) {
	for oi, o in fp.outs {
		if o.op == .sum && fp.isum[o.col] && fp.nul[o.col] {
			// an int column only summed, with null cells: the group's sum is null when its fold
			// read no cell — the per-group non-null count tells no values from a sum of 0
			mut a := answers[oi]
			for gi in glo .. ghi {
				a.nul[gi] = g.inn[gi * fp.cols.len + o.col] == 0
			}
			continue
		}
		if o.op in [.key, .nth, .kcast, .count, .alias, .post] || (o.op == .sum && fp.isum[o.col])
			|| (done.len > 0 && done[oi]) {
			continue
		}
		mut a := answers[oi]
		if o.op in [.sum, .mean] && fa_fsc(fp, o.col) {
			// https://github.com/cx-home/cx-core-code/issues/339 S5: the scan's sums — the blocks
			// fa_fold adds over the layout, and its left fold over the count for a mean
			for gi in glo .. ghi {
				a.flts[gi] = if o.op == .sum {
					g.fsum[o.col].sum(gi)
				} else {
					g.fmean[o.col][gi] / f64(g.counts[gi])
				}
			}
			continue
		}
		if o.op == .mean && fp.isum[o.col] {
			// the int sum over the cells read; a group of nulls only is the walker's
			for gi in glo .. ghi {
				y := gi * fp.cols.len + o.col
				if g.inn[y] == 0 {
					a.bail = true
					return
				}
				a.flts[gi] = f64(g.isum[y]) / f64(g.inn[y])
			}
			continue
		}
		if o.op == .arith {
			if fa_out_int(fp, oi) {
				for gi in glo .. ghi {
					x := fa_int_at(fp, g, answers, o.a, gi)
					y := fa_int_at(fp, g, answers, o.b, gi)
					mut r := ?i64(none)
					if o.aop == `-` {
						r = checked_sub_i64(x, y)
					} else if o.aop == `+` {
						r = checked_add_i64(x, y)
					} else {
						r = checked_mul_i64(x, y)
					}
					a.ints[gi] = r or {
						a.bail = true
						return
					}
				}
			} else {
				// a quotient of two floats only: an int operand, or a zero divisor, is the walker's
				if o.aop == `/` && (fa_out_int(fp, o.a) || fa_out_int(fp, o.b)) {
					a.bail = true
					return
				}
				for gi in glo .. ghi {
					x := fa_flt_at(fp, g, answers, o.a, gi)
					y := fa_flt_at(fp, g, answers, o.b, gi)
					if o.aop == `/` {
						if y == 0.0 {
							a.bail = true
							return
						}
						a.flts[gi] = x / y
						continue
					}
					// the walker's float lane: `+` folds from 0.0, `*` from 1.0
					a.flts[gi] = match o.aop {
						`-` {
							x - y
						}
						`+` {
							mut acc := 0.0
							acc += x
							acc += y
							acc
						}
						else {
							mut acc := 1.0
							acc *= x
							acc *= y
							acc
						}
					}
				}
			}
			continue
		}
		fa_fold(o, fp, g, lays, glo, ghi, mut a)
	}
}

// fa_runs_off (CX_FUSED_RUNS=0): a key in order is grouped by hash as any other (cx-core-code#309;
// a measurement reads both)
const fa_runs_off = os.getenv('CX_FUSED_RUNS') == '0'

// fa_runs_rows — the first rows fa_runs_asc reads on the caller's thread before a worker starts
const fa_runs_rows = 4096

// FaAsc is one chunk range's answer to fa_runs_asc: whether its key cells are plain ints in
// non-decreasing order, how many rows it read, its first and last key.
struct FaAsc {
mut:
	ok    bool
	n     int
	first i64
	last  i64
	raw   int // chunks read at the column's width (fa_asc_raw)
}

// g_fa_asc_raw counts the chunks a run pass's in-order check read at the key column's width;
// g_fa_dis_seg the groups a run distinct count copied a chunk segment at a time
// (fused_raw_key_test.v). fa_raw_key_off (CX_FUSED_RAW_KEY=0) and g_fa_raw_key_off (a test's):
// cx.Column.int_value a row, as before (cx-core-code#309; a measurement reads both).
__global g_fa_asc_raw = u64(0)
__global g_fa_dis_seg = u64(0)
__global g_fa_raw_key_off = false

const fa_raw_key_off = os.getenv('CX_FUSED_RAW_KEY') == '0'

// fa_asc_block — the rows fa_asc_raw compares before it looks at what it found
const fa_asc_block = 1024

// fa_asc_raw answers whether rows [0, n) of an integer column's values `p` at width `w` (8 or
// 4) are in non-decreasing order: a block of rows is compared with no branch a row (an or of
// the compares), so a key in order costs a load and a compare a row (cx-core-code#309; q21's
// in-order check read cx.Column.int_value a row, 19 worker ms at SF1, W/sym29).
@[direct_array_access]
fn fa_asc_raw(p voidptr, w int, n int) bool {
	mut lo := 1
	for lo < n {
		hi := if n - lo > fa_asc_block { lo + fa_asc_block } else { n }
		mut bad := 0
		if w == 8 {
			pv := unsafe { &i64(p) }
			for i in lo .. hi {
				if unsafe { pv[i] < pv[i - 1] } {
					bad = 1
				}
			}
		} else {
			pv := unsafe { &i32(p) }
			for i in lo .. hi {
				if unsafe { pv[i] < pv[i - 1] } {
					bad = 1
				}
			}
		}
		if bad != 0 {
			return false
		}
		lo = hi
	}
	return true
}

// fa_asc_range reads int key field `f` over chunks [c_lo, c_hi).
fn fa_asc_range(l &cx.ShapedRecordList, f int, c_lo int, c_hi int) FaAsc {
	mut r := FaAsc{
		ok: true
	}
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		rows := ch.rows
		if rows == 0 {
			continue
		}
		c := ch.col(f)
		if c.kind() != .integer || c.scalar_type() != .int_type || !c.all_valid() {
			r.ok = false
			return r
		}
		mut prev := c.int_value(0)
		if r.n == 0 {
			r.first = prev
		} else if prev < r.last {
			r.ok = false
			return r
		}
		kw := c.width()
		kp := c.values_ptr()
		if !fa_raw_key_off && !g_fa_raw_key_off && kw in [4, 8] && !isnil(kp) {
			if !fa_asc_raw(kp, kw, rows) {
				r.ok = false
				return r
			}
			prev = fa_int_cell(kp, kw, rows - 1)
			r.raw++
		} else {
			for i in 1 .. rows {
				v := c.int_value(i)
				if v < prev {
					r.ok = false
					return r
				}
				prev = v
			}
		}
		r.last = prev
		r.n += rows
	}
	return r
}

// fa_runs_asc answers whether the plan's key is one int field whose cells — no null, every chunk
// an int column — are in non-decreasing order over the whole list, so each key's rows lie side by
// side and its groups are its runs (cx-core-code#309). The first fa_runs_rows rows are read on
// the caller's thread (a key in no order answers false there), the rest on t workers by chunk
// range, each stopping at its first row out of order.
fn fa_runs_asc(l &cx.ShapedRecordList, fp &FaPlan, t int) bool {
	if fa_runs_off || fp.parts.len != 1 || fp.kdict[0] || fp.ktext[0] || fp.pack
		|| l.chunks.len == 0 {
		return false
	}
	f := fp.parts[0]
	ch0 := l.chunks[0]
	if ch0.rows == 0 {
		return false
	}
	c0 := ch0.col(f)
	if c0.kind() != .integer || c0.scalar_type() != .int_type || !c0.all_valid() {
		return false
	}
	n0 := if ch0.rows < fa_runs_rows { ch0.rows } else { fa_runs_rows }
	mut prev := c0.int_value(0)
	for i in 1 .. n0 {
		v := c0.int_value(i)
		if v < prev {
			return false
		}
		prev = v
	}
	nch := l.chunks.len
	mut rs := []FaAsc{len: t}
	fw_run_pass(t, fn [l, f, nch, t, mut rs] (w int) {
		rs[w] = fa_asc_range(l, f, nch * w / t, nch * (w + 1) / t)
	})
	mut have := false
	mut last := i64(0)
	for r in rs {
		g_fa_asc_raw += u64(r.raw)
		if !r.ok {
			return false
		}
		if r.n == 0 {
			continue
		}
		if have && r.first < last {
			return false
		}
		last = r.last
		have = true
	}
	return have
}

// fa_run_size_off (CX_FUSED_RUN_SIZE=0): a run pass's arrays grow a push at a time, and its merge
// keeps no keys (cx-core-code#309; a measurement reads both).
const fa_run_size_off = os.getenv('CX_FUSED_RUN_SIZE') == '0'

// g_fa_run_starts counts the run passes whose ranges read their first slots from the groups'
// offsets (fused_run_starts_test.v). fa_run_starts_off (CX_FUSED_RUN_STARTS=0): through a copy of
// the offsets, as before (cx-core-code#309; a measurement reads both).
__global g_fa_run_starts = u64(0)

const fa_run_starts_off = os.getenv('CX_FUSED_RUN_STARTS') == '0'

// g_fa_run_direct counts the chunks whose groups a run pass opened in the reserved room
// (fused_run_open_test.v). fa_run_open_off (CX_FUSED_RUN_OPEN=0): by appends, as before
// (cx-core-code#309; a measurement reads both).
__global g_fa_run_direct = u64(0)

const fa_run_open_off = os.getenv('CX_FUSED_RUN_OPEN') == '0'

// fa_int_cell is row i of an integer column's values `p` at width `w`, widened (cx.Column.
// int_value's cell).
@[inline]
fn fa_int_cell(p voidptr, w int, i int) i64 {
	return match w {
		1 { i64(unsafe { &i8(p)[i] }) }
		2 { i64(unsafe { &i16(p)[i] }) }
		4 { i64(unsafe { &i32(p)[i] }) }
		else { unsafe { &i64(p)[i] } }
	}
}

// g_fa_run_counted counts the run ranges whose groups' rows were counted from their runs
// (fused_run_count_test.v). fa_run_count_env_off (CX_FUSED_RUN_COUNT=0) and g_fa_run_count_off (a
// test's): every row's group written and walked again to count it, as before (cx-core-code#309;
// a measurement reads both).
__global g_fa_run_counted = u64(0)
__global g_fa_run_count_off = false

const fa_run_count_env_off = os.getenv('CX_FUSED_RUN_COUNT') == '0'

// fa_run_open_w opens a run pass's groups over one chunk's `rows` key cells `kp` (width `kw`),
// in the reserved room from group `n` on (`rprev` the key of the group before): a row opens a
// group when its key differs from the row before it. With `wpg` each row's group is written at
// pg[i]; with `cnt` each group's count gains its run's rows in this chunk (the group before the
// chunk's first opening gains the rows up to it). With `zero` a group opened writes zeros to its
// count and its sums' cells; without, they are fresh pages' zeros already (piece 82). It answers
// the groups and the last key.
@[direct_array_access]
fn fa_run_open_w(kp voidptr, kw int, rows int, row int, nc int, n0 int, rprev0 i64, pc &i64, pf &int, pcn &int, psum &i64, pmx &i64, pmn &i64, pnn &int, pg &int, wpg bool, cnt bool, zero bool) (int, i64) {
	mut n := n0
	mut rprev := rprev0
	mut st := 0
	unsafe {
		for i in 0 .. rows {
			v := fa_int_cell(kp, kw, i)
			if n == 0 || v != rprev {
				if cnt && n > 0 {
					pcn[n - 1] += i - st
				}
				st = i
				rprev = v
				pc[n] = v
				pf[n] = row + i
				if zero {
					pcn[n] = 0
					for ci in 0 .. nc {
						psum[n * nc + ci] = 0
						pmx[n * nc + ci] = 0
						pmn[n * nc + ci] = 0
						pnn[n * nc + ci] = 0
					}
				}
				n++
			}
			if wpg {
				pg[i] = n - 1
			}
		}
		if cnt && n > 0 {
			pcn[n - 1] += rows - st
		}
	}
	return n, rprev
}

// g_fa_run_fresh counts the run ranges that opened their groups on fresh pages with no zero store
// (piece 82, fused_run_pages_test.v): the count and the sums' cells of a group are the block's
// zeros. fa_run_fresh_env_off (CX_FUSED_RUN_FRESH=0) and g_fa_run_fresh_off (a test's): each
// group opened writes its zeros, as before (a measurement reads both).
__global g_fa_run_fresh = u64(0)
__global g_fa_run_fresh_off = false

const fa_run_fresh_env_off = os.getenv('CX_FUSED_RUN_FRESH') == '0'

// g_fa_run_paged counts the run ranges whose arrays were carved from one paged block
// (fused_run_pages_test.v). fa_run_pages_off (CX_FUSED_RUN_PAGES=0) and g_fa_run_pages_off (a
// test's): heap arrays grown by fa_run_reserve, as before (cx-core-code#309; a measurement reads
// both).
__global g_fa_run_paged = u64(0)
__global g_fa_run_pages_off = false

const fa_run_pages_off = os.getenv('CX_FUSED_RUN_PAGES') == '0'

// fa_run_pages carves a run range's per-group arrays — key codes (one part), first rows, counts,
// and per read column the sum, prefix extremes and cell count — for `n` groups, and with `lay`
// its rows' group array (len n, every slot written by the scan), from ONE block of paged scratch
// (fa_scratch) held in pt.scr: a range of n rows opens at most n groups, so no array grows, and
// only the pages written are touched. False (pt unchanged) when the block is not a mapping (below
// fa_scratch_min, off macOS, refused): a carved heap array would be a pointer inside another.
fn fa_run_pages(mut pt FaPart, n int, nc int, lay bool) bool {
	cells := n * (3 + 4 * nc + if lay { 1 } else { 0 })
	m0 := pt.scr.maps.len
	blk := fa_scratch[i64](mut pt.scr, cells)
	if pt.scr.maps.len == m0 {
		return false
	}
	base := unsafe { &u8(blk.data) }
	mut at := usize(0)
	pt.tab.codes = fa_carve[i64](base, &at, n)
	pt.first = fa_carve[int](base, &at, n)
	pt.counts = fa_carve[int](base, &at, n)
	pt.sum = fa_carve[i64](base, &at, n * nc)
	pt.pmax = fa_carve[i64](base, &at, n * nc)
	pt.pmin = fa_carve[i64](base, &at, n * nc)
	pt.nn = fa_carve[int](base, &at, n * nc)
	if lay {
		pt.gid = fa_carve[int](base, &at, n)
		unsafe {
			pt.gid.len = n
		}
	}
	stdatomic.add_u64(&g_fa_run_paged, 1)
	return true
}

// fa_carve answers an empty array of room `n` at byte `at` of a paged block and moves `at` past it.
fn fa_carve[T](base &u8, at &usize, n int) []T {
	mut a := []T{}
	unsafe {
		a.data = voidptr(base + *at)
		a.len = 0
		a.cap = n
		*at += usize(n) * sizeof(T)
	}
	return a
}

// fa_run_reserve gives a run range's per-group arrays room for `n` groups (nc read columns).
// https://github.com/cx-home/cx-core-code/issues/339 S2 (reserve + write; P1 fa-push-probe): g_fa_push_appends counts the
// groups fa_scan opened by appending each of a new group's cells (first, count, and per summed
// column sum / max / min / cell count: a call and a copy an array), g_fa_push_ptr the groups it
// opened by writing those cells in place, in room made once a chunk for the chunk's rows;
// g_fa_answer_appends / g_fa_answer_ptr the same for the answer chunks' per-group columns (the
// groups' first rows, the folds' cells, the null masks). g_fa_push_off (a test's) and CX_FA_PUSH=0:
// appended, as before.
__global g_fa_push_appends = u64(0)
__global g_fa_push_ptr = u64(0)
__global g_fa_answer_appends = u64(0)
__global g_fa_answer_ptr = u64(0)
__global g_fa_push_off = false
// cx-core-code#339 S2-fix: g_fa_push_room counts the groups of room fa_scan's push made in a part's
// group arrays (the growth of pt.first's capacity) — a few-group key must not pay a chunk's rows of
// room in every part
__global g_fa_push_room = u64(0)

const fa_push_env_off = os.getenv('CX_FA_PUSH') == '0'

// fa_grow_room makes room in pt's group arrays when a new group finds one full (cx-core-code#339
// S2-fix): every group array at once, by doubling — the groups opened so far again, at least 64 — so
// the room follows the groups opened, not a chunk's rows (a few-group key at all cores paid a chunk's
// rows of room in every part). g_fa_push_room counts the groups of room made.
@[noinline]
fn fa_grow_room(mut pt FaPart, nc int) {
	n := pt.first.len
	g := if n < 64 { 64 } else { n }
	cap0 := pt.first.cap
	pt.first.ensure_cap(n + g)
	pt.counts.ensure_cap(pt.counts.len + g)
	if nc > 0 {
		m := g * nc
		pt.sum.ensure_cap(pt.sum.len + m)
		pt.pmax.ensure_cap(pt.pmax.len + m)
		pt.pmin.ensure_cap(pt.pmin.len + m)
		pt.nn.ensure_cap(pt.nn.len + m)
	}
	if pt.first.cap > cap0 {
		stdatomic.add_u64(&g_fa_push_room, pt.first.cap - cap0)
	}
}

// fa_open_cells opens a group in place: its first row `f`, a zero count and, a summed column each, a
// zero sum, max, min and cell count — the cells the appends wrote; a full array first grows
// (fa_grow_room), a compare a new group, not a row
@[direct_array_access; inline]
fn fa_open_cells(mut pt FaPart, f int, nc int) {
	if pt.first.len >= pt.first.cap || pt.counts.len >= pt.counts.cap || (nc > 0
		&& (pt.sum.len + nc > pt.sum.cap || pt.pmax.len + nc > pt.pmax.cap
		|| pt.pmin.len + nc > pt.pmin.cap || pt.nn.len + nc > pt.nn.cap)) {
		fa_grow_room(mut pt, nc)
	}
	unsafe {
		n := pt.first.len
		mut pf := &int(pt.first.data)
		pf[n] = f
		pt.first.len = n + 1
		c := pt.counts.len
		mut pc := &int(pt.counts.data)
		pc[c] = 0
		pt.counts.len = c + 1
		if nc > 0 {
			s := pt.sum.len
			mut ps := &i64(pt.sum.data)
			mut px := &i64(pt.pmax.data)
			mut pm := &i64(pt.pmin.data)
			mut pn := &int(pt.nn.data)
			for j in 0 .. nc {
				ps[s + j] = 0
				px[pt.pmax.len + j] = 0
				pm[pt.pmin.len + j] = 0
				pn[pt.nn.len + j] = 0
			}
			pt.sum.len = s + nc
			pt.pmax.len += nc
			pt.pmin.len += nc
			pt.nn.len += nc
		}
	}
}

fn fa_run_reserve(mut pt FaPart, n int, nc int) {
	pt.tab.codes.ensure_cap(n)
	pt.first.ensure_cap(n)
	pt.counts.ensure_cap(n)
	if nc > 0 {
		pt.sum.ensure_cap(n * nc)
		pt.pmax.ensure_cap(n * nc)
		pt.pmin.ensure_cap(n * nc)
		pt.nn.ensure_cap(n * nc)
	}
}

// fa_run_merge joins the ranges' groups of a key in order (FaPlan.runs) into `g`: each range's
// groups, in key order, follow the last range's — its first group is the last range's last one
// when their keys are equal (a run across the two ranges), every other is new — so a local
// group's merged group is its place, found with no table. `keys`: g.dkeys takes each group's key
// (a [?to-map]'s table reads them there, fa_int_to_map).
// fa_run_merge_par_min — the fewest merged groups whose ranges' groups fa_run_merge copies on the
// workers, a range a worker (cx-core-code#309 piece 72, merge_par); fa_run_merge_par_off
// (CX_FUSED_MERGE_PAR=0): the caller copies every range's, as before. g_fa_run_merge_par counts the
// merges on the workers; g_fa_run_merge_par_all (a test's): every merge of two or more ranges.
const fa_run_merge_par_min = 65536

// fa_unfilled_off (CX_FUSED_UNFILLED=0): fa_scan's chunk buffers and the workers' merged arrays
// and fa_irun_list's zero-filled, as before piece 76; g_fa_scan_unfilled / g_fa_merge_unfilled /
// g_fa_irun_unfilled count them unfilled
const fa_unfilled_off = os.getenv('CX_FUSED_UNFILLED') == '0'

__global g_fa_scan_unfilled = u64(0)
__global g_fa_merge_unfilled = u64(0)
__global g_fa_irun_unfilled = u64(0)
const fa_run_merge_par_off = os.getenv('CX_FUSED_MERGE_PAR') == '0'

// g_fa_merge_nosum counts the run merges of a grouping that sums no int column, made with no int
// sums or cell counts (piece 89, fused_merge_nosum_test.v); fa_merge_nosum_env_off
// (CX_FUSED_MERGE_NOSUM=0) and g_fa_merge_nosum_off (a test's): made, as before.
__global g_fa_merge_nosum = u64(0)
__global g_fa_merge_nosum_off = false

const fa_merge_nosum_env_off = os.getenv('CX_FUSED_MERGE_NOSUM') == '0'

// https://github.com/cx-home/cx-core-code/issues/339 S1 (one-part merge): g_fa_merge_inserts counts the groups the
// merge of fa_range_groups put into its merged table (gt) or its packed-code map, one a merged group;
// g_fa_onepart_runs the merges of ONE part that took the part's groups as the merged groups (no table, no
// copy per group). g_fa_onepart_off (a test's) and CX_FA_ONEPART=0: the merge as before.
__global g_fa_merge_inserts = u64(0)
__global g_fa_onepart_runs = u64(0)
__global g_fa_onepart_off = false

const fa_onepart_env_off = os.getenv('CX_FA_ONEPART') == '0'

__global g_fa_run_merge_par = u64(0)
__global g_fa_run_merge_par_all = false

// fa_run_merge_part copies one range's groups to their merged places from `off` on — its first
// rows, counts and (keys) keys, from local group `skip` on (a first group that continues the last
// range's run is that range's: the caller adds its count) — and answers its local-to-merged map.
@[direct_array_access]
fn fa_run_merge_part(pt &FaPart, off int, skip int, keys bool, pf voidptr, pc voidptr, pk voidptr) []int {
	n := pt.tab.n
	mut gm := if fa_unfilled_off { []int{len: n} } else { fa_unfilled[int](n) }
	for lg in 0 .. n {
		gm[lg] = off + lg
	}
	m := n - skip
	if m > 0 {
		unsafe {
			vmemcpy(&int(pf) + off + skip, &int(pt.first.data) + skip, m * int(sizeof(int)))
			vmemcpy(&int(pc) + off + skip, &int(pt.counts.data) + skip, m * int(sizeof(int)))
			if keys {
				vmemcpy(&i64(pk) + off + skip, &i64(pt.tab.codes.data) + skip, m * int(sizeof(i64)))
			}
		}
	}
	return gm
}

@[direct_array_access]
fn fa_run_merge(parts []FaPart, nc int, keys bool, mut g FaGroups) {
	mut total := 0
	mut have := false
	mut last := i64(0)
	for pt in parts {
		n := pt.tab.n
		if n == 0 {
			continue
		}
		total += n
		if have && pt.tab.codes[0] == last {
			total--
		}
		last = pt.tab.codes[n - 1]
		have = true
	}
	par := parts.len > 1 && !fa_run_merge_par_off
		&& (total >= fa_run_merge_par_min || g_fa_run_merge_par_all)
	// cx-core-code#309 piece 76 (unfilled): on the workers every merged group's first row, count
	// and key is copied from its range (the ranges' places tile 0 .. total), so those arrays are
	// not zero-filled; the int sums are added into (zeroed), and the caller's merge adds counts
	if par && !fa_unfilled_off {
		g.first = fa_unfilled[int](total)
		g.counts = fa_unfilled[int](total)
		if keys {
			g.dkeys = fa_unfilled[i64](total)
		}
		g_fa_merge_unfilled++
	} else {
		g.first = []int{len: total}
		g.counts = []int{len: total}
		if keys {
			g.dkeys = []i64{len: total}
		}
	}
	g.isum = []i64{len: total * nc}
	g.inn = []int{len: total * nc}
	if par {
		// cx-core-code#309 piece 72 (merge_par): each range's place is a prefix over the ranges'
		// groups, so each copies its own on a worker; a run across two ranges keeps its first
		// range's first row and takes the later ranges' counts here, in range order
		mut offs := []int{len: parts.len}
		mut skips := []int{len: parts.len}
		mut b := 0
		mut hv := false
		mut lk := i64(0)
		for pi, pt in parts {
			n := pt.tab.n
			mut off := b
			if n > 0 {
				if hv && pt.tab.codes[0] == lk {
					off--
					skips[pi] = 1
				}
				lk = pt.tab.codes[n - 1]
				hv = true
				b = off + n
			}
			offs[pi] = off
		}
		pf := g.first.data
		pc := g.counts.data
		mut pk := unsafe { nil }
		if keys {
			pk = g.dkeys.data
		}
		// piece 78 (pool): the kept workers (fused_pool.v); each part writes its own map's slot
		// (the closure's copy of `gms` shares its cells)
		mut gms := [][]int{len: parts.len}
		ptp := unsafe { &FaPart(parts.data) }
		fw_run(parts.len, fn [ptp, offs, skips, keys, pf, pc, pk, mut gms] (pi int) {
			gms[pi] = fa_run_merge_part(unsafe { &ptp[pi] }, offs[pi], skips[pi], keys, pf, pc, pk)
		})
		g.gmaps = gms
		for pi, pt in parts {
			if skips[pi] == 1 {
				g.counts[offs[pi]] += pt.counts[0]
			}
		}
		g.n = total
		g_fa_run_merge_par++
		return
	}
	mut base := 0
	have = false
	for pt in parts {
		n := pt.tab.n
		mut gm := []int{len: n}
		if n > 0 {
			mut off := base
			mut skip := 0
			if have && pt.tab.codes[0] == last {
				off--
				skip = 1
			}
			for lg in 0 .. n {
				gm[lg] = off + lg
				g.counts[off + lg] += pt.counts[lg]
			}
			for lg in skip .. n {
				g.first[off + lg] = pt.first[lg]
			}
			if keys {
				for lg in skip .. n {
					g.dkeys[off + lg] = pt.tab.codes[lg]
				}
			}
			last = pt.tab.codes[n - 1]
			have = true
			base = off + n
		}
		g.gmaps << gm
	}
	g.n = total
}

// fa_seg_claim_isums merges the workers' int sums on the claimed segment route (slice 4c) into
// g.isum / g.inn, or answers false (the comprehension leaves to the grouped pass, which answers the
// walker's refusal). A worker's chunks are no range, so the left fold's every prefix in row order
// is bounded, not read: worker w's share of a row-order prefix lies in [pmin, pmax] when it claimed
// its chunks ascending, in [S - 2 pmax + pmin, S - 2 pmin + pmax] (S its total) when descending
// (each chunk's rows in order; the share is S less the scan's prefix through the chunk plus the
// chunk's own prefix), and is not bounded otherwise (false); the prefix is within the workers'
// bounds added, each checked as the ranges' prefixes were.
fn fa_seg_claim_isums(fp &FaPlan, mut g FaGroups, parts []FaPart) bool {
	nc := fp.cols.len
	mut lob := []i64{len: g.n * nc}
	mut hib := []i64{len: g.n * nc}
	for pi, pt in parts {
		if pt.cdir == 2 && pt.tab.n > 0 {
			fa_why(1140)
			return false
		}
		gm := g.gmaps[pi]
		for lg in 0 .. pt.tab.n {
			gi := gm[lg]
			for ci in 0 .. nc {
				if !fp.isum[ci] {
					continue
				}
				x := lg * nc + ci
				y := gi * nc + ci
				mut lo := pt.pmin[x]
				mut hi := pt.pmax[x]
				if pt.cdir == -1 {
					s := pt.sum[x]
					d1 := checked_sub_i64(s, pt.pmax[x]) or { return false }
					d2 := checked_sub_i64(d1, pt.pmax[x]) or { return false }
					lo = checked_add_i64(d2, pt.pmin[x]) or { return false }
					e1 := checked_sub_i64(s, pt.pmin[x]) or { return false }
					e2 := checked_sub_i64(e1, pt.pmin[x]) or { return false }
					hi = checked_add_i64(e2, pt.pmax[x]) or { return false }
				}
				lob[y] = checked_add_i64(lob[y], lo) or {
					fa_why(1141)
					return false
				}
				hib[y] = checked_add_i64(hib[y], hi) or {
					fa_why(1142)
					return false
				}
				g.isum[y] = checked_add_i64(g.isum[y], pt.sum[x]) or {
					fa_why(1143)
					return false
				}
				g.inn[y] += pt.nn[x]
			}
		}
	}
	for gi in 0 .. g.n {
		for ci in 0 .. nc {
			y := gi * nc + ci
			if fp.isum[ci] && fp.imean[ci] && (hib[y] > fa_exact_max || lob[y] < -fa_exact_max) {
				fa_why(1144)
				return false
			}
		}
	}
	return true
}

// fa_fold_claim computes laid-out column output `o` (.mean or .sum) for groups [glo, ghi) on the
// claimed segment route (slice 4c): 4 groups at a time, their 4 chains folded in one loop chunk by
// chunk — each group its own accumulator over its own cells in row order (the chunks in order, a
// chunk's cells of the group in row order), the same adds as one group at a time: the same bits.
fn fa_fold_claim(o FaOut, ly &FaLayout, g &FaGroups, glo int, ghi int, mut ans FaAnswer) {
	if o.op !in [.mean, .sum] {
		ans.bail = true
		return
	}
	cl := ly.cl
	t := cl.t
	j := ly.cj
	cw := cl.w
	ptab := unsafe { &int(cl.tab.data) }
	pown := unsafe { &int(cl.owner.data) }
	png := unsafe { &int(cl.ng.data) }
	plm := unsafe { &int(cl.lmap.data) }
	pbufs := unsafe { &voidptr(cl.bufs.data) }
	poff := unsafe { &i64(cl.off.data) }
	mean := o.op == .mean
	mut b := glo
	for b < ghi {
		nq := if ghi - b < 4 { ghi - b } else { 4 }
		mut s0 := 0.0
		mut s1 := 0.0
		mut s2 := 0.0
		mut s3 := 0.0
		mut f0 := FBlockSum{}
		mut f1 := FBlockSum{}
		mut f2 := FBlockSum{}
		mut f3 := FBlockSum{}
		mut i0 := 0
		mut i1 := 0
		mut i2 := 0
		mut i3 := 0
		for c in 0 .. cl.nch {
			w := unsafe { pown[c] }
			ng := unsafe { png[c] }
			base := unsafe { ptab + c * cw }
			rows := unsafe { base[ng] }
			// slice 4c-b: the chunk's cells in its owner's own buffer at the chunk's offset
			blk := unsafe { &f64(pbufs[w]) + int(poff[c]) + j * rows }
			mut n0 := 0
			mut n1 := 0
			mut n2 := 0
			mut n3 := 0
			mut p0 := unsafe { &f64(nil) }
			mut p1 := unsafe { &f64(nil) }
			mut p2 := unsafe { &f64(nil) }
			mut p3 := unsafe { &f64(nil) }
			for q in 0 .. nq {
				lg := unsafe { plm[(b + q) * t + w] }
				if lg < 0 || lg >= ng {
					continue
				}
				a := unsafe { base[lg] }
				n := unsafe { base[lg + 1] } - a
				if n <= 0 {
					continue
				}
				pq := unsafe { blk + a }
				match q {
					0 {
						p0 = pq
						n0 = n
					}
					1 {
						p1 = pq
						n1 = n
					}
					2 {
						p2 = pq
						n2 = n
					}
					else {
						p3 = pq
						n3 = n
					}
				}
			}
			mut m := n0
			if n1 < m {
				m = n1
			}
			if n2 < m {
				m = n2
			}
			if n3 < m {
				m = n3
			}
			if mean {
				for x in 0 .. m {
					unsafe {
						s0 += p0[x]
						s1 += p1[x]
						s2 += p2[x]
						s3 += p3[x]
					}
				}
				for x in m .. n0 {
					s0 += unsafe { p0[x] }
				}
				for x in m .. n1 {
					s1 += unsafe { p1[x] }
				}
				for x in m .. n2 {
					s2 += unsafe { p2[x] }
				}
				for x in m .. n3 {
					s3 += unsafe { p3[x] }
				}
			} else {
				// RULING SUM-270 (a): fixed blocks of 65,536 of each group's cells in row order
				for x in 0 .. m {
					unsafe {
						f0.add(i0, p0[x])
						f1.add(i1, p1[x])
						f2.add(i2, p2[x])
						f3.add(i3, p3[x])
					}
					i0++
					i1++
					i2++
					i3++
				}
				for x in m .. n0 {
					f0.add(i0, unsafe { p0[x] })
					i0++
				}
				for x in m .. n1 {
					f1.add(i1, unsafe { p1[x] })
					i1++
				}
				for x in m .. n2 {
					f2.add(i2, unsafe { p2[x] })
					i2++
				}
				for x in m .. n3 {
					f3.add(i3, unsafe { p3[x] })
					i3++
				}
			}
		}
		for q in 0 .. nq {
			gi := b + q
			if mean {
				s := match q {
					0 { s0 }
					1 { s1 }
					2 { s2 }
					else { s3 }
				}
				ans.flts[gi] = s / f64(g.counts[gi])
			} else {
				ans.flts[gi] = match q {
					0 { f0.sum() }
					1 { f1.sum() }
					2 { f2.sum() }
					else { f3.sum() }
				}
			}
		}
		b += nq
	}
}

// fa_range_groups answers the groups and folded outputs by chunk ranges on t workers: each range's
// local groups merged in range order, an int sum folded per range and merged exactly, every other
// read column laid out per group and folded; none when a range or a fold bails.
fn fa_range_groups(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int) ?(FaGroups, []&FaAnswer) {
	// cx-core-code#309 piece 94 (run_two): a key in order whose read columns are all counted
	// distinct from the column — the groups counted a range, then written in place with their
	// distinct counts, no block a range and no merge (fused_agg_run_two.v)
	if t > 1 && fa_run_two_ok(l, p, fp) {
		return fa_run_two(l, p, fp, t)
	}
	nc := fp.cols.len
	nch := l.chunks.len
	mut los := []int{len: t}
	mut his := []int{len: t}
	mut row0s := []int{len: t}
	mut nrows := []int{len: t}
	for w in 0 .. t {
		los[w] = nch * w / t
		his[w] = nch * (w + 1) / t
		row0s[w] = l.starts[los[w]]
		nrows[w] = l.starts[his[w]] - row0s[w]
	}
	ph0 := if fa_phases_on { i64(time.sys_mono_now()) } else { i64(0) }
	if fa_phases_on {
		g_fa_ph_lay_ns = 0
	}
	// slice 4c (seg_claim): the chunks claimed from one counter, the cells in one buffer and the
	// offsets in one table, sized here (fa_seg_claim_new); released after the folds
	mut cscr := FaScratch{}
	defer {
		cscr.release()
	}
	mut cl := fa_seg_claim_new(l, fp, t, mut cscr)
	claim := !isnil(cl)
	mut parts := []FaPart{}
	if t == 1 {
		if claim {
			parts << fa_scan(l, p, fp, 0, nch, 0, l.starts[nch], cl, 0)
		} else {
			parts << fa_scan(l, p, fp, 0, nch, 0, nrows[0], unsafe { nil }, 0)
		}
	} else if claim {
		parts = []FaPart{len: t}
		pp := unsafe { &FaPart(parts.data) }
		call := cl
		all := l.starts[nch]
		fw_run(t, fn [l, p, fp, nch, all, call, pp] (w int) {
			unsafe {
				pp[w] = fa_scan(l, p, fp, 0, nch, 0, all, call, w)
			}
		})
	} else {
		// piece 78 (pool): the kept workers (fused_pool.v)
		parts = []FaPart{len: t}
		pp := unsafe { &FaPart(parts.data) }
		fw_run(t, fn [l, p, fp, los, his, row0s, nrows, pp] (w int) {
			unsafe {
				pp[w] = fa_scan(l, p, fp, los[w], his[w], row0s[w], nrows[w], nil, 0)
			}
		})
	}
	if claim {
		g_fa_seg_claims++
	}
	ph1 := if fa_phases_on { i64(time.sys_mono_now()) } else { i64(0) }
	// a run pass's paged blocks (fa_run_pages): read by the merge and fa_place, then unmapped
	defer {
		for i in 0 .. parts.len {
			parts[i].scr.release()
		}
	}
	for pt in parts {
		if pt.bail {
			fa_why(1099)
			return none
		}
	}
	if parts.any(it.iidx) {
		g_fa_int_index_runs++
	}
	// the merge: the ranges in chunk order, so the groups are in first-appearance order
	mut g := FaGroups{}
	kk := fp.kk()
	mut gt := fa_route_table(fp)
	// a packed key of few codes: a local group's merged group is found at its code
	pack_idx := fp.pack && (i64(1) << u32(fp.pbits)) <= fa_pack_span
	mut gmap := []int{}
	if pack_idx {
		gmap = []int{len: 1 << u32(fp.pbits), init: -1}
		g_fa_pack_index_runs++
	}
	if fp.runs {
		// a key in order: each range's groups follow the last range's (fa_run_merge), no table.
		// cx-core-code#309 piece 89 (merge_nosum): a grouping that sums no int column merges no
		// int sums or cell counts — every reader of g.isum / g.inn asks fp.isum first (q21's
		// $supps and $lates: two zeroed arrays of ~1.5 million cells each, read by no output)
		nosum := nc > 0 && !fa_merge_nosum_env_off && !g_fa_merge_nosum_off && !fp.isum.any(it)
		if nosum {
			g_fa_merge_nosum++
		}
		fa_run_merge(parts, if nosum { 0 } else { nc }, fp.isseq && !fa_run_size_off, mut g)
	}
	// https://github.com/cx-home/cx-core-code/issues/339 S1 (one-part merge): ONE part's groups are the merged groups —
	// group i stays i, its first row and count are the part's (the arrays taken, not copied), the int sums zeroed for
	// the sum pass below; no second table, no push per group (g10 on one core: the merge was 44 % of the query). A
	// claimed segment pass (slice 4c) keeps its merge (design of record, issuecomment-7411251398).
	one := parts.len == 1 && !fp.runs && !claim && !fa_onepart_env_off && !g_fa_onepart_off
		&& parts[0].first.len >= parts[0].tab.n && parts[0].counts.len >= parts[0].tab.n
	if one {
		n := parts[0].tab.n
		g.n = n
		unsafe {
			g.first = parts[0].first[..n]
			g.counts = parts[0].counts[..n]
		}
		if fp.isum.any(it) {
			g.isum = []i64{len: n * nc}
			g.inn = []int{len: n * nc}
		}
		mut gm := []int{len: n}
		pg := unsafe { &int(gm.data) }
		for i in 0 .. n {
			unsafe {
				pg[i] = i
			}
		}
		g.gmaps << gm
		g_fa_onepart_runs++
	}
	for pt in parts {
		if fp.runs || one {
			break
		}
		mut gm := []int{len: pt.tab.n}
		for lg in 0 .. pt.tab.n {
			mut gi := 0
			mut fresh := false
			if pack_idx {
				pcode := pt.tab.codes[lg]
				gi = gmap[pcode]
				if gi < 0 {
					gi = g.n
					g.n++
					gmap[pcode] = gi
					fresh = true
				}
			} else {
				gi, fresh = gt.find(pt.tab.codes, lg * kk)
			}
			if fresh {
				g.first << pt.first[lg]
				g.counts << 0
				for _ in 0 .. nc {
					g.isum << 0
					g.inn << 0
				}
			} else if claim && pt.first[lg] < g.first[gi] {
				// slice 4c: a worker's chunks are no range — a group's first row is the least
				g.first[gi] = pt.first[lg]
			}
			g.counts[gi] += pt.counts[lg]
			gm[lg] = gi
		}
		g.gmaps << gm
	}
	if !pack_idx && !fp.runs && !one {
		g.n = gt.n
	}
	if !fp.runs && !one {
		g_fa_merge_inserts += u64(g.n)
	}
	if claim && g.n > 1 {
		// slice 4c: the groups in the order of their first rows (first-appearance order, as the
		// ranges in chunk order gave it): each group's first row with its number in the low 24
		// bits (g.n <= fa_pack_span), sorted
		mut ord := []i64{len: g.n}
		for gi in 0 .. g.n {
			ord[gi] = (i64(g.first[gi]) << 24) | i64(gi)
		}
		mut sorted := true
		for gi in 1 .. g.n {
			if ord[gi] < ord[gi - 1] {
				sorted = false
				break
			}
		}
		if !sorted {
			ord.sort()
			mut rank := []int{len: g.n}
			mut nfirst := []int{len: g.n}
			mut ncounts := []int{len: g.n}
			for r in 0 .. g.n {
				gi := int(ord[r] & 0xffffff)
				rank[gi] = r
				nfirst[r] = g.first[gi]
				ncounts[r] = g.counts[gi]
			}
			unsafe {
				g.first = nfirst
				g.counts = ncounts
			}
			for pi in 0 .. g.gmaps.len {
				for lg in 0 .. g.gmaps[pi].len {
					g.gmaps[pi][lg] = rank[g.gmaps[pi][lg]]
				}
			}
		}
	}
	// the int sums: each range's total joins the group's in range order, the range's every
	// prefix checked (an overflow anywhere in the left fold leaves the comprehension to the
	// grouped pass, which answers the walker's refusal)
	// (cx-core-code#309: a grouping that sums no int walks no group here)
	any_isum := fp.isum.any(it)
	if claim && any_isum && !fa_seg_claim_isums(fp, mut g, parts) {
		return none
	}
	for pi, pt in parts {
		if !any_isum || claim {
			break
		}
		gm := g.gmaps[pi]
		for lg in 0 .. pt.tab.n {
			gi := gm[lg]
			for ci in 0 .. nc {
				if !fp.isum[ci] {
					continue
				}
				x := lg * nc + ci
				y := gi * nc + ci
				s := g.isum[y]
				checked_add_i64(s, pt.pmax[x]) or {
					fa_why(1136)
					return none
				}
				checked_add_i64(s, pt.pmin[x]) or {
					fa_why(1137)
					return none
				}
				g.isum[y] = checked_add_i64(s, pt.sum[x]) or {
					fa_why(1138)
					return none
				}
				if fp.imean[ci] && (s + pt.pmax[x] > fa_exact_max || s + pt.pmin[x] < -fa_exact_max) {
					fa_why(1139)
					return none
				}
				g.inn[y] += pt.nn[x]
			}
		}
	}
	if fp.fsc.len > 0 {
		// https://github.com/cx-home/cx-core-code/issues/339 S5: one part's groups are the merged
		// groups in the same order (each fresh in turn), so its scan sums are theirs
		if parts.len != 1 || g.n != parts[0].tab.n {
			fa_why(1506)
			return none
		}
		fa_fsum_room(mut parts[0], fp, 0)
		g.fsum = parts[0].fsum
		g.fmean = parts[0].fmean
		stdatomic.add_u64(&g_fa_scan_fsums, fp.fsc.filter(it).len)
	}
	ph2 := if fa_phases_on { i64(time.sys_mono_now()) } else { i64(0) }
	// the layout: each laid-out column's values per group, in row order
	mut lays := []&FaLayout{}
	mut corr_walk := false
	// the layouts' pages: every worker writes them (fa_place) and the folds read them; unmapped
	// when the folds are done (the answers hold their own cells)
	mut scr := FaScratch{}
	defer {
		scr.release()
	}
	if claim {
		// slice 4c: the fold reads the chunk table — no lists; a merged group's local group a worker
		cl.lmap = []int{len: g.n * t, init: -1}
		for w in 0 .. g.gmaps.len {
			gm := g.gmaps[w]
			for lg in 0 .. gm.len {
				cl.lmap[gm[lg] * t + w] = lg
			}
		}
		mut j := 0
		for ci in 0 .. nc {
			mut ly := &FaLayout{}
			if fp.lay[ci] {
				ly.cl = cl
				ly.cj = j
				j++
			}
			lays << ly
		}
		g_fa_seg_runs++
	} else if fp.lay.any(it) && fa_seg_ok(fp) {
		// https://github.com/cx-home/cx-core-code/issues/270: the scan's segments, a group's in range order
		lays = fa_seg_lays(fp, &g, parts)
		g_fa_seg_runs++
	} else if fp.lay.any(it) && t == 1 && fa_corr_walk_ok(fp, unsafe { &parts[0] }) {
		// https://github.com/cx-home/cx-core-code/issues/339 P8 (K1): the correlations walk the
		// part's rows after the answers are made (fa_corr_walk), no layout
		corr_walk = true
		for _ in 0 .. nc {
			lays << &FaLayout{}
		}
	} else if fp.lay.any(it) {
		g.offs = []int{len: g.n + 1}
		unsafe {
			po := &int(g.offs.data)
			pc := &int(g.counts.data)
			for gi in 0 .. g.n {
				po[gi + 1] = po[gi] + pc[gi]
			}
		}
		total := g.offs[g.n]
		g_fa_lay_unfilled++
		g_fa_gid_direct++
		if fa_place_joint(fp) {
			g_fa_place_joint++
		}
		for ci in 0 .. nc {
			mut ly := &FaLayout{}
			if fp.lay[ci] {
				// not zero-filled: fa_place writes every slot (a group's slots are its rows), and a
				// fill is a pass over the whole layout on this thread before the workers write it
				if fp.flt[ci] {
					ly.flts = fa_scratch[f64](mut scr, total)
				} else {
					ly.ints = fa_scratch[i64](mut scr, total)
				}
				if fp.nul[ci] {
					ly.ok = fa_scratch[bool](mut scr, total)
				}
			}
			lays << ly
		}
		mut starts := [][]int{cap: parts.len}
		if fp.runs && !fa_run_starts_off {
			// cx-core-code#309, a key in order: a range's local group lg is merged group gm[0] + lg
			// (fa_run_merge), so its first slots are the groups' offsets from gm[0] on, copied — and
			// only its first group can hold rows of the ranges before it (`carry` of them, when it
			// is the group the last range ended in: a range of one group passes the run on). No
			// copy of the offsets, no walk through it.
			mut last_gi := -1
			mut carry := 0
			for pi, pt in parts {
				n := pt.tab.n
				mut st := []int{len: n}
				if n > 0 {
					g0 := g.gmaps[pi][0]
					unsafe { vmemcpy(st.data, &int(g.offs.data) + g0, n * int(sizeof(int))) }
					if g0 == last_gi {
						st[0] += carry
						if n == 1 {
							carry += pt.counts[0]
						}
					}
					if n > 1 || g0 != last_gi {
						last_gi = g0 + n - 1
						carry = pt.counts[n - 1]
					}
				}
				starts << st
			}
			g_fa_run_starts++
		} else {
			mut fill := g.offs[..g.n].clone()
			for pi, pt in parts {
				gm := g.gmaps[pi]
				mut st := []int{len: pt.tab.n}
				for lg in 0 .. pt.tab.n {
					gi := gm[lg]
					st[lg] = fill[gi]
					fill[gi] += pt.counts[lg]
				}
				starts << st
			}
		}
		if t == 1 {
			fa_place(l, p, fp, unsafe { &parts[0] }, starts[0], 0, nch, lays)
		} else {
			ptp := unsafe { &FaPart(parts.data) }
			fw_run(t, fn [l, p, fp, ptp, starts, los, his, lays] (w int) {
				fa_place(l, p, fp, unsafe { &ptp[w] }, starts[w], los[w], his[w], lays)
			})
		}
	} else {
		for _ in 0 .. nc {
			lays << &FaLayout{}
		}
	}
	ph3 := if fa_phases_on { i64(time.sys_mono_now()) } else { i64(0) }
	// the folds, the groups split over the workers
	answers := fa_answers(fp, g.n)
	// cx-core-code#309: a key in order's distinct counts of a column no other output reads, from
	// the column's rows (fused_agg_run_distinct.v); the folds skip them
	mut done := []bool{}
	if fp.runs && fp.rdis.any(it) {
		done = fa_run_dis_done(fp)
		rt := if t < g.n { t } else { g.n }
		if rt <= 1 {
			fa_run_dis_range(l, p, fp, &g, 0, g.n, answers, done)
		} else {
			gp := &g
			fw_run(rt, fn [l, p, fp, gp, rt, answers, done] (w int) {
				fa_run_dis_range(l, p, fp, gp, gp.n * w / rt, gp.n * (w + 1) / rt, answers, done)
			})
		}
		g_fa_run_distinct++
	}
	if corr_walk {
		done = []bool{len: fp.outs.len}
		fa_corr_walk(l, p, fp, unsafe { &parts[0] }, &g, answers, mut done)
	}
	if parts.len == 1 && parts[0].topr.len > 0 {
		// cx-core-code#339 T1: the scan's top-N runs are the answers; the fold skips them
		done = fa_top_scan_answers(fp, &g, unsafe { &parts[0] }, answers, done)
	}
	folds := fp.outs.any(!(it.op in [.key, .nth, .kcast, .count, .alias, .post]
		|| (it.op == .sum && fp.isum[it.col] && !fp.nul[it.col])))
	if folds && claim {
		// slice 4c: the workers claim blocks of 4 groups (fa_fold_claim folds a block's 4 chains
		// in one loop)
		nb := (g.n + 3) / 4
		rt := if t < nb { t } else { nb }
		gp := &g
		call := cl
		fw_run(rt, fn [fp, gp, lays, nb, call, answers, done] (w int) {
			for {
				b := int(C.atomic_fetch_add_u64(voidptr(&call.fnext), 1))
				if b >= nb {
					break
				}
				e := if b * 4 + 4 < gp.n { b * 4 + 4 } else { gp.n }
				fa_fold_range(fp, gp, lays, b * 4, e, answers, done)
			}
		})
		for a in answers {
			if a.bail {
				fa_why(1205)
				return none
			}
		}
	} else if folds {
		rt := if t < g.n { t } else { g.n }
		if rt <= 1 {
			fa_fold_range(fp, &g, lays, 0, g.n, answers, done)
		} else {
			gp := &g
			fw_run(rt, fn [fp, gp, lays, rt, answers, done] (w int) {
				fa_fold_range(fp, gp, lays, gp.n * w / rt, gp.n * (w + 1) / rt, answers, done)
			})
		}
		for a in answers {
			if a.bail {
				fa_why(1204)
				return none
			}
		}
	}
	if fa_phases_on {
		ph4 := i64(time.sys_mono_now())
		ms := 1000000.0
		sc := f64(ph1 - ph0) / ms
		la := f64(g_fa_ph_lay_ns) / f64(t) / ms
		mg := f64(ph2 - ph1) / ms
		sl := f64(ph3 - ph2) / ms
		fo := f64(ph4 - ph3) / ms
		to := f64(ph4 - ph0) / ms
		eprintln('FA-SCAN scan=${sc:.3f} lay=${la:.3f} merge=${mg:.3f} seglays=${sl:.3f} fold=${fo:.3f} total=${to:.3f} workers=${t} groups=${g.n} direct_groups=${g_fa_scan_direct_groups} pass_allocs=${g_fa_scan_pass_allocs} widens=${g_fa_int_widens} warm=${g_fa_scan_warm}')
	}
	return g, answers
}

// fa_part_min_groups — a first chunk that opens more groups takes the partitioned pass
const fa_part_min_groups = 4096

// eval_for_comp_fused_agg answers `f` by the aggregate kernels over `l`, or none (the grouped
// pass runs it).
fn eval_for_comp_fused_agg(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, env &MatchEnv) ?cx.Node {
	pe0 := time.sys_mono_now()
	g_fa_ph[0] = 0
	mut fp := fa_plan(f, p, l, env)?
	g_fa_pq[0] = time.sys_mono_now()
	// a binding the yield does not read is a plain field (it cannot refuse)
	for e in p.exprs {
		if !e.is_field() {
			fa_why(1221)
			return none
		}
	}
	// cx-core-code#273 piece 153 (pres_bits, fused_pres_bits.v): a [?to-map] of ($key, LITERAL) of
	// a dense grouping with nothing after the group-by is its presence table, one byte a key
	// (TPC-H q22's $buyers) — no group's first row, count or number is made
	if mv := fa_pres_bits_map(f, p, l, &fp) {
		g_fa_map_comp = unsafe { nil }
		g_fa_map_done = true
		g_fa_map_runs++
		g_fa_pres_maps++
		g_fused_runs++
		g_fused_agg_runs++
		return mv
	}
	nch := l.chunks.len
	t := fused_workers(nch)
	// many groups: partitioned by the key's hash (fused_agg_part.v); few: by chunk range
	mut g := FaGroups{}
	mut answers := []&FaAnswer{}
	// a one-text-key partition takes the run route with the native kernel on (fk_on: cx build
	// --native) or off: its one walk per partition read q3 and q7 even or faster than the intern's
	// partitions with the kernel over them (fa_intern, fa_part_fold, fk_part_run) — cx-core-code#169
	// one narrow int key that folds nothing: grouped by the key's offset in one walk
	// (fused_agg_dense.v; TPC-H q22's $buyers)
	mut dense := false
	if fa_dense_ok(p, &fp) {
		if dg := fa_dense_groups(l, &fp) {
			g = dg
			answers = fa_answers(&fp, g.n)
			dense = true
		}
	}
	g_fa_pq[1] = time.sys_mono_now()
	// https://github.com/cx-home/cx-core-code/issues/339 S5b (a): the training run generates the
	// fa-isum units OUT at one worker asks for (fa_scan), whatever route its own workers take
	if !dense && native_train {
		fk_isum_train(l, p, &fp)
	}
	if dense {
		g_fa_dense_runs++
	} else if t > 1 && nch > 1 && fp.parts.len == 1 && fp.ktext[0] && fa_text_many(l, &fp, fa_part_min_groups) {
		if fa_debug {
			eprintln('fused_agg: a one-text-key pass takes the run route (native kernel ${fk_on})')
		}
		// one text key of many groups: its rows listed by hash partition with their read cells,
		// each partition coded and folded in one walk over its run (fa_irun_fold)
		g_fa_ph[0] = time.sys_mono_now()
		fa_intern_runs(l, p, mut fp, t, 1)
		g, answers = fa_part_groups(l, p, &fp, t) or {
			fa_runs_release(mut fp)
			return none
		}
		fa_runs_release(mut fp)
	} else {
		if fp.ktext.any(it) {
			fa_intern(l, mut fp, t)
		}
		g_fa_pq[2] = time.sys_mono_now()
		if fp.parts.len > 1 {
			// a tuple key whose parts fit one code: one code a row and a group (fused_agg_pack.v)
			fa_pack_plan(l, mut fp, t)
		}
		g_fa_pq[3] = time.sys_mono_now()
		// one int key that arrives in non-decreasing order (TPC-H's lineitem by l_orderkey): its
		// groups are the key's runs — the range pass with no hash table and no merge table,
		// whatever their number (cx-core-code#309); a pass that bails leaves the passes below
		mut runs_done := false
		if t > 1 && nch > 1 && fa_runs_asc(l, &fp, t) {
			fp.runs = true
			dis := fa_run_dis_plan(mut fp)
			if rg, ra := fa_range_groups(l, p, &fp, t) {
				g = rg
				answers = unsafe { ra }
				runs_done = true
			} else {
				fp.runs = false
				if dis {
					fa_run_dis_undo(mut fp)
				}
			}
		}
		g_fa_pq[4] = time.sys_mono_now()
		mut many := !runs_done && t > 1 && nch > 1 && fa_part_estimate(l, &fp, fa_part_min_groups)
		// https://github.com/cx-home/cx-core-code/issues/270 slice 5: a correlation's packed key that folds in
		// waves judges its groups over more than the first chunk (fwv_many: H2O g1q9's first chunk
		// holds about 5,000 rows and opens about 3,900 of its 10,000 groups)
		if !many && !runs_done && t > 1 && nch > 1 && fp.pack && fp.outs.any(it.op == .corr)
			&& fa_wave_ok(&fp) {
			many = fwv_many(l, &fp, fa_part_min_groups)
		}
		g_fa_pq[5] = time.sys_mono_now()
		pack_runs := !fk_on || !(fa_pack_runs_env_off || g_fa_pack_runs_off)
		if many && pack_runs && fp.parts.len == 1 && !fp.ktext[0] && !fp.pack
			&& (!fp.kdict[0] || !(fa_dict_runs_env_off || g_fa_dict_runs_off))
			&& !fa_int_runs_env_off && !g_fa_int_runs_off {
			// cx-core-code#309 (int_runs): one int key of many groups whose values span a code
			// takes the packed key's run route below (the code its value less its least value);
			// https://github.com/cx-home/cx-core-code/issues/270 (design slice 2): one dictionary key takes its
			// dictionary index as its code, the span the dictionary's length — no pass over the rows
			fa_pack_plan_k(l, mut fp, t, 1)
			if fp.pack {
				if fp.kdict[0] {
					g_fa_dict_runs++
				}
				g_fa_int_runs++
				if fa_debug {
					eprintln('fused_agg: one int key of many groups takes a code (${fp.pbits} bits)')
				}
			}
		}
		g_fa_pq[6] = time.sys_mono_now()
		if runs_done {
			g_fa_run_groups++
		} else if many && fp.pack && pack_runs {
			// a packed key of many groups: its rows listed by hash partition with the code and the
			// read cells, each partition folded in one walk over its run — the interpreted path, and
			// since cx-core-code#309 (pack_runs) the native tier's too: its row-list partitions
			// (fa_part_fold over fa_part_groups' rows) read each partition's rows back from the
			// whole list's columns part by part (H2O g1q10: fa_part_fold the workers' wall)
			// https://github.com/cx-home/cx-core-code/issues/270 (fused_agg_drun.v): codes few enough for an array
			// fold by the code on the workers, the floats listed by code range — the run route's bytes
			mut drun := false
			// https://github.com/cx-home/cx-core-code/issues/270 slice 4 (fused_agg_wave.v): the fold in waves — the
			// float cells through a reused ring by owner range, no list of every row
			if fa_wave_ok(&fp) {
				if wg, wa := fa_wave_groups(l, p, &fp, t) {
					g = wg
					answers = unsafe { wa }
					drun = true
				}
			}
			if !drun && fa_drun_ok(&fp) {
				if dg, da := fa_drun_groups(l, p, &fp, t) {
					g = dg
					answers = unsafe { da }
					drun = true
				}
			}
			if !drun && fp.parts.len == 1 && fp.kdict[0] {
				// a dictionary key the fold by code did not take: the partition route, as before
				fp.pack = false
				g, answers = fa_part_groups(l, p, &fp, t)?
			} else if !drun {
				fan := fa_part_fan(l, &fp, t)
				if fan > 1 {
					g_fa_fanned_runs++
				}
				if fa_debug {
					eprintln('fused_agg: a packed key of many groups takes the run route (native kernel ${fk_on}, fan ${fan})')
				}
				g_fa_ph[0] = time.sys_mono_now()
				fa_intern_runs(l, p, mut fp, t, fan)
				g, answers = fa_part_groups(l, p, &fp, t) or {
					fa_runs_release(mut fp)
					return none
				}
				fa_runs_release(mut fp)
			}
		} else if many {
			g, answers = fa_part_groups(l, p, &fp, t)?
		} else {
			// https://github.com/cx-home/cx-core-code/issues/270: the segment route for few groups — a first chunk that opens at
			// most fa_part_min_groups (the estimate `many` read; one worker's or one chunk's range
			// pass takes a key of many groups too, which keeps the layout)
			// https://github.com/cx-home/cx-core-code/issues/270 slice 4b: a key of few groups keeps this route (the
			// waves' few-group branch is gone; design slice 4a makes the route itself cheaper)
			est := t > 1 && nch > 1
			// https://github.com/cx-home/cx-core-code/issues/339 S5: one part sums its float
			// columns read only by [$sum] and mean in the scan (fa_fsum_plan)
			if t == 1 {
				fa_fsum_plan(mut fp)
			}
			fp.seg = nch > 0 && fa_seg_plan(&fp)
				&& (est || !fa_part_estimate(l, &fp, fa_part_min_groups))
			if t == 1 {
				// cx-core-code#339 T1: one part — a column read only by top-Ns keeps its runs in
				// the scan, not laid out (fused_agg_top_scan.v)
				fa_top_scan_plan(mut fp)
			}
			g, answers = fa_range_groups(l, p, &fp, t)?
		}
	}
	r := fa_agg_finish(f, l, env, fp, g, answers, t)?
	if fa_phases && g_fa_ph[0] != 0 {
		pe := time.sys_mono_now()
		ms := fn (a i64, b i64) f64 {
			return f64(b - a) / 1000000.0
		}
		eprintln('FA-RUN t=${t} groups=${g.n} np=${fp.irun_np} pre=${ms(pe0, g_fa_ph[0])} count=${ms(g_fa_ph[0], g_fa_ph[1])} list=${ms(g_fa_ph[1], g_fa_ph[2])} fold=${ms(g_fa_ph[2], g_fa_ph[3])} rank=${ms(g_fa_ph[3], g_fa_ph[4])} scatter=${ms(g_fa_ph[4], g_fa_ph[5])} finish=${ms(g_fa_ph[5], pe)} total=${ms(pe0, pe)} ms')
		eprintln('FA-PRE plan=${ms(pe0, g_fa_pq[0])} dense=${ms(g_fa_pq[0], g_fa_pq[1])} intern=${ms(g_fa_pq[1], g_fa_pq[2])} pack=${ms(g_fa_pq[2], g_fa_pq[3])} runsasc=${ms(g_fa_pq[3], g_fa_pq[4])} est=${ms(g_fa_pq[4], g_fa_pq[5])} packk=${ms(g_fa_pq[5], g_fa_pq[6])} fan=${ms(g_fa_pq[6], g_fa_ph[0])} FA-FIN head=${ms(g_fa_ph[5], g_fa_pq[8])} seq=${ms(g_fa_pq[8], g_fa_pq[9])} cols=${ms(g_fa_pq[9], pe)} ms')
	}
	return r
}

// fa_agg_finish answers comprehension `f` over `l` from its groups `g0` and their folded outputs
// `answers` (plan `fp0`, t workers): the groups' [where]s, order and limit, then the yield's
// values — eval_for_comp_fused_agg's second half, and fa_run_two_kept's (fused_run_two_kept.v),
// whose groups are a filtered list's kept rows' (cx-core-code#309 piece 127).
fn fa_agg_finish(f cx.ProgramForComp, l &cx.ShapedRecordList, env &MatchEnv, fp0 FaPlan, g0 FaGroups, answers []&FaAnswer, t int) ?cx.Node {
	mut fp := fp0
	mut g := g0
	// an aggregate that answers null for some group (cx-core-code#263) is written as a record
	// field's null cell; read by an [order-by], an arith output, a [?str] hole or a sequence item
	// it leaves the comprehension to the walker
	if fa_null_read(&fp, answers) {
		fa_why(1490)
		return none
	}
	// a key part cast per group (kcast): every group's cast an int, else the walker's (its error)
	for o in fp.outs {
		if o.op != .kcast {
			continue
		}
		for lo := 0; lo < g.n; lo += cx.chunk_rows_max {
			hi := if lo + cx.chunk_rows_max < g.n { lo + cx.chunk_rows_max } else { g.n }
			kc := l.gather_field(fp.parts[o.part], g.first[lo..hi])?
			for x in 0 .. hi - lo {
				n := cast_to_int(kc.cell(x))
				if !n.is_scalar_node() || n.scalar_kind() != .int_type || !n.scalar_value().is_int() {
					fa_why(1491)
					return none
				}
			}
		}
	}
	// the names bound after the group-by that the kernels do not fold (FaOp.post): every group's,
	// before the [where]s and the [order-by] (none of which reads one), as the walker binds them
	if fp.pexprs.len > 0 {
		fa_post_eval(mut fp, &g, answers, l, env, []int{len: g.n, init: index}, true) or {
			fa_why(1493)
			return none
		}
	}
	// the groups in the answer's order: first appearance, or the [order-by]'s stable sort of the
	// groups by their order keys (columnar.md §5.5), the walker's node order
	mut kcols := []&cx.Column{}
	if fp.order.len > 0 || fp.isstr {
		for f0 in fp.parts {
			kcols << l.gather_field(f0, g.first[..g.n])?
		}
	}
	// cx-core-code#309 piece 105 (ord_ident): a [?to-map] of ($key, an int the kernels fold) with
	// nothing after the group-by keeps the groups in their own order — its map is made here,
	// before the order's array (every group's number: 1.5 million ints for q21's $supps, made on
	// this thread and walked twice by fa_int_to_map); none from it: the passes below, as before
	if !fa_ord_ident_env_off && !g_fa_ord_ident_off && g.n > 0 && fp.isseq && !fp.isstr && !fp.tmap
		&& fp.having.len == 0 && fp.order.len == 0 && fp.opost.len == 0 && fp.pexprs.len == 0
		&& !(fp.limit >= 0 && g.n > fp.limit) && fp.seqo.len == 2 && fp.seqo[0] >= 0
		&& fp.seqo[1] >= 0 && !fp.tuple && fp.parts.len == 1 && !fp.kdict[0] && !fp.ktext[0]
		&& !isnil(g_fa_map_comp) && g_fa_map_comp == voidptr(f.clauses.data)
		&& f.outer_form == .sequence && f.path.len == 0 && !fa_int_map_off {
		mut ik0 := fp.seqo[0]
		for fp.outs[ik0].op == .alias {
			ik0 = fp.outs[ik0].a
		}
		mut ix1 := fp.seqo[1]
		for fp.outs[ix1].op == .alias {
			ix1 = fp.outs[ix1].a
		}
		if fp.outs[ik0].op == .key && fa_out_int(&fp, ix1) {
			g.ord_ident = true
			if imv := fa_int_to_map(l, &fp, &g, answers, ix1, []int{}) {
				g_fa_map_comp = unsafe { nil }
				g_fa_map_done = true
				g_fa_map_runs++
				g_fa_int_maps++
				g_fused_runs++
				g_fused_agg_runs++
				g_fa_ord_ident++
				return imv
			}
			g.ord_ident = false
		}
	}
	g_fa_pq[8] = time.sys_mono_now()
	mut ord := []int{len: g.n, init: index}
	if fp.having.len > 0 {
		// the groups every [where] after the group-by keeps, in first-appearance order (the walker
		// judges each group's [where]s before its [order-by] sorts the kept ones, stably)
		// many groups (cx-core-code#309: q18 judges 1.5 million): a range of them a worker, the
		// kept ones joined in group order — the answer the one loop gives
		hmin := if g_fa_having_min > 0 { g_fa_having_min } else { fa_having_min_groups }
		mut ht := if fa_having_par_off { 1 } else { t }
		if ht > g.n / hmin {
			ht = g.n / hmin
		}
		if ht > 1 {
			mut parts := []FaKept{len: ht}
			hfp := unsafe { &fp }
			hg := unsafe { &g }
			fw_run_pass(ht, fn [hfp, hg, answers, ht, mut parts] (w int) {
				parts[w] = fa_having_range(hfp, hg, answers, int(i64(hg.n) * w / ht), int(i64(hg.n) * (w + 1) / ht))
			})
			mut nk := 0
			for pt in parts {
				if pt.bail {
					fa_why(1495)
					return none
				}
				nk += pt.gs.len
			}
			ord = []int{cap: nk}
			for pt in parts {
				ord << pt.gs
			}
			g_fa_having_par++
		} else {
			pt := fa_having_range(&fp, &g, answers, 0, g.n)
			if pt.bail {
				fa_why(1495)
				return none
			}
			ord = unsafe { pt.gs }
		}
	}
	if fp.opost.len > 0 {
		// a null order key sorts last in either direction (keyed_lt): the walker's to place
		for oi in fp.opost {
			pv := fp.postv[oi]
			for gi in ord {
				if order_key_is_null(pv[gi]) {
					fa_why(1496)
					return none
				}
			}
		}
		g_fa_order_posts++
	}
	if fp.order.len > 0 {
		mut keys := []FaOrdKey{cap: fp.order.len}
		for ki, oi in fp.order {
			keys << fa_ord_key(&fp, &g, answers, kcols, oi, fp.odesc[ki])
		}
		// cx-core-code#309 (q10, q03): a small [limit] after the order keeps the first N groups
		// of the stable order by one walk (fa_top_groups), no sort of every group
		if !fa_top_off && fp.limit > 0 && fp.limit <= fa_top_max && ord.len > fa_top_ratio * fp.limit
			&& fa_top_ok(keys, ord) {
			ord = fa_top_groups(ord, keys, fp.limit)
			g_fa_top_sorts++
		} else {
			fa_sort_groups(mut ord, keys)
		}
	}
	// a [limit N] / [take N] after the order: the first N groups (cx-core-code#163, TPC-H q10)
	if fp.limit >= 0 && ord.len > fp.limit {
		ord = ord[..fp.limit].clone()
	}
	// cx-core-code#309 piece 84: the record bindings made late, for the groups the answer keeps
	fa_post_late(mut fp, ord)
	// the yield's post fields, for the groups the answer keeps (the walker yields only those)
	if fp.pexprs.len > 0 {
		fa_post_eval(mut fp, &g, answers, l, env, ord, false) or {
			fa_why(1494)
			return none
		}
	}
	name := if f.outer_form == .array { arr_marker_name } else { '' }
	if fp.isstr {
		// one string per group, each piece written as eval_str writes it
		mut results := []cx.Node{cap: g.n}
		for gi in ord {
			mut buf := []u8{cap: 64}
			for sp in fp.strp {
				if sp.out < 0 {
					unsafe { buf.push_many(sp.lit.str, sp.lit.len) }
					continue
				}
				v := fa_node_at(&fp, &g, answers, kcols, sp.out, gi)
				if v.is_scalar_node() {
					sv := v.scalar_node()
					if sv.data_type == cx.ScalarType.int_type && sv.value.is_int() {
						str_push_i64(mut buf, sv.value.int_value())
						continue
					}
				}
				piece := render_str_hole_value(v) or {
					fa_why(1500)
					return none
				}
				unsafe { buf.push_many(piece.str, piece.len) }
			}
			results << cx.mk_string(str_of_buf(mut buf))
		}
		r := for_comp_shape(f, results) or {
			fa_why(1501)
			return none
		}
		g_fused_runs++
		g_fused_agg_runs++
		return r
	}
	if fp.isseq {
		// one sequence per group, its items the outputs as the walker binds them (cx-core-code#163
		// lever 12)
		// cx-core-code#309 (q20's $shipped): a [?to-map] of a grouping by a tuple of int parts, its
		// pairs ($key, a fold) — a lazy map with its lookup table beside it (fa_tuple_to_map); $key is
		// no sequence the items below make, so anything it does not answer is the walker's
		if fp.tmap {
			if isnil(g_fa_map_comp) || g_fa_map_comp != voidptr(f.clauses.data) || fp.seqo.len != 2 {
				fa_why(1504)
				return none
			}
			mut tx := fp.seqo[1]
			for fp.outs[tx].op == .alias {
				tx = fp.outs[tx].a
			}
			mv := fa_tuple_to_map(l, &fp, &g, answers, tx, ord) or {
				fa_why(1505)
				return none
			}
			g_fa_map_comp = unsafe { nil }
			g_fa_map_done = true
			g_fa_map_runs++
			g_fa_tuple_maps++
			g_fused_runs++
			g_fused_agg_runs++
			return mv
		}
		// each key part's cell at each group's first row, gathered a chunk's rows at a time (a gather
		// takes at most cx.chunk_rows_max rows; TPC-H q21's groupings by order key hold 1.5 million)
		// cx-core-code#163 (q22's $buyers): a [?to-map] of a dense grouping, its pairs ($key, LITERAL) —
		// a lazy map with a presence table beside it (fa_pres_to_map): a later kernel's [$present
		// [$map:get M K]] reads the table, and no key cell, entry or index is made until a read needs one
		if g.dkeys.len == g.n && g.n > 0 && fp.seqo.len == 2 && fp.seqo[0] >= 0 && fp.seqo[1] < 0
			&& !fp.tuple && fp.parts.len == 1 && !isnil(g_fa_map_comp)
			&& g_fa_map_comp == voidptr(f.clauses.data) && f.outer_form == .sequence && f.path.len == 0 {
			mut k0 := fp.seqo[0]
			for fp.outs[k0].op == .alias {
				k0 = fp.outs[k0].a
			}
			if fp.outs[k0].op == .key {
				if mv := fa_pres_to_map(g.dkeys, ord, fp.seqlit[1]) {
					g_fa_map_comp = unsafe { nil }
					g_fa_map_done = true
					g_fa_map_runs++
					g_fa_pres_maps++
					g_fused_runs++
					g_fused_agg_runs++
					return mv
				}
			}
		}
		// cx-core-code#309 (q21's $supps / $lates): a [?to-map] of a grouping by one int field, its
		// pairs ($key, an int the kernels fold) — a lazy map with its lookup table beside it
		// (fa_int_to_map): the kernels that read it later read the table, and no key cell, entry or
		// index is made until a read needs one
		if g.n > 0 && fp.seqo.len == 2 && fp.seqo[0] >= 0 && fp.seqo[1] >= 0 && !fp.tuple
			&& fp.parts.len == 1 && !fp.kdict[0] && !fp.ktext[0] && !isnil(g_fa_map_comp)
			&& g_fa_map_comp == voidptr(f.clauses.data) && f.outer_form == .sequence && f.path.len == 0
			&& !fa_int_map_off {
			mut k0 := fp.seqo[0]
			for fp.outs[k0].op == .alias {
				k0 = fp.outs[k0].a
			}
			mut x1 := fp.seqo[1]
			for fp.outs[x1].op == .alias {
				x1 = fp.outs[x1].a
			}
			if fp.outs[k0].op == .key && fa_out_int(&fp, x1) {
				if mv := fa_int_to_map(l, &fp, &g, answers, x1, ord) {
					g_fa_map_comp = unsafe { nil }
					g_fa_map_done = true
					g_fa_map_runs++
					g_fa_int_maps++
					g_fused_runs++
					g_fused_agg_runs++
					return mv
				}
			}
			// a float the kernels fold (fused_agg_flt_map.v: q02's $least, q18's $big)
			if fp.outs[k0].op == .key && !fa_out_int(&fp, x1) {
				if mv := fa_flt_to_map(l, &fp, &g, answers, x1, ord) {
					g_fa_map_comp = unsafe { nil }
					g_fa_map_done = true
					g_fa_map_runs++
					g_fused_runs++
					g_fused_agg_runs++
					return mv
				}
			}
		}
		// cx-core-code#309 (q18's $big: 57 of 1.5 million groups kept): when a [where] or a [limit]
		// after the group-by dropped groups, the key cells are gathered for the answer's groups
		// alone, in its order — kn[part][i] is then the key of ord[i], else of group i (`kpos`)
		kept := !fa_keys_kept_env_off && !g_fa_keys_kept_off && ord.len < g.n
		mut kn := [][]cx.Node{len: fp.parts.len}
		for pi, f0 in fp.parts {
			if kept {
				mut ns := []cx.Node{cap: ord.len}
				for lo := 0; lo < ord.len; lo += cx.chunk_rows_max {
					hi := if lo + cx.chunk_rows_max < ord.len { lo + cx.chunk_rows_max } else { ord.len }
					mut rows := []int{len: hi - lo}
					for i in 0 .. hi - lo {
						rows[i] = g.first[ord[lo + i]]
					}
					col := l.gather_field(f0, rows) or {
						fa_why(1503)
						return none
					}
					for i in 0 .. hi - lo {
						ns << col.cell(i)
					}
				}
				kn[pi] = ns
				continue
			}
			mut ns := []cx.Node{cap: g.n}
			for lo := 0; lo < g.n; lo += cx.chunk_rows_max {
				hi := if lo + cx.chunk_rows_max < g.n { lo + cx.chunk_rows_max } else { g.n }
				col := l.gather_field(f0, g.first[lo..hi]) or {
					fa_why(1503)
					return none
				}
				for i in 0 .. hi - lo {
					ns << col.cell(i)
				}
			}
			kn[pi] = ns
		}
		if kept {
			g_fa_keys_kept++
		}
		// the one source of a [?to-map] (eval_to_map_directive), its pairs ($key, X) of a one-part
		// int key: the map built from the groups in their order, one entry each — the entry
		// [?to-map] builds for an int key (its value), the keys distinct as the groups' are
		if fp.seqo.len == 2 && fp.seqo[0] >= 0 && !fp.tuple && fp.parts.len == 1 && !fp.kdict[0]
			&& !fp.ktext[0] && !isnil(g_fa_map_comp) && g_fa_map_comp == voidptr(f.clauses.data)
			&& f.outer_form == .sequence && f.path.len == 0 {
			mut k0 := fp.seqo[0]
			for fp.outs[k0].op == .alias {
				k0 = fp.outs[k0].a
			}
			if fp.outs[k0].op == .key {
				mut x1 := fp.seqo[1]
				for x1 >= 0 && fp.outs[x1].op == .alias {
					x1 = fp.outs[x1].a
				}
				o1 := if x1 >= 0 { fp.outs[x1] } else { FaOut{} }
				mut entries := []cx.MapEntry{cap: ord.len}
				mut ok := true
				for oi, gi in ord {
					kpos := if kept { oi } else { gi }
					kc := kn[0][kpos]
					if !kc.is_scalar_node() || kc.scalar_kind() != .int_type || !kc.scalar_value().is_int() {
						ok = false
						break
					}
					entries << cx.MapEntry{
						key_type:  .int_type
						key_value: cx.sv_of(kc.scalar_value().int_value())
						value:     if x1 < 0 {
							fp.seqlit[1]
						} else {
							match o1.op {
								.key { kn[0][kpos] }
								.nth { kn[o1.part][kpos] }
								.kcast { cast_to_int(kn[o1.part][kpos]) }
								else { fa_node_at(&fp, &g, answers, kcols, x1, gi) }
							}
						}
					}
				}
				if ok {
					g_fa_map_comp = unsafe { nil }
					g_fa_map_done = true
					g_fa_map_runs++
					g_fused_runs++
					g_fused_agg_runs++
					return cx.mk_map(entries)
				}
			}
		}
		mut results := []cx.Node{cap: ord.len}
		for opos, gi in ord {
			kpos := if kept { opos } else { gi }
			mut items := []cx.Node{cap: fp.seqo.len}
			for si, oi in fp.seqo {
				if oi < 0 {
					items << fp.seqlit[si]
					continue
				}
				mut x := oi
				for fp.outs[x].op == .alias {
					x = fp.outs[x].a
				}
				o := fp.outs[x]
				items << match o.op {
					.key { kn[0][kpos] }
					.nth { kn[o.part][kpos] }
					.kcast { cast_to_int(kn[o.part][kpos]) }
					else { fa_node_at(&fp, &g, answers, kcols, x, gi) }
				}
			}
			results << cx.mk_sequence_node(cx.SequenceNode{
				items: items
			})
		}
		r := for_comp_shape(f, results) or {
			fa_why(1502)
			return none
		}
		g_fused_runs++
		g_fused_agg_runs++
		return r
	}
	g_fa_pq[9] = time.sys_mono_now()
	// the answer's columns, a chunk of groups at a time; an answer of more than one chunk is written
	// by the workers, a contiguous range of its chunks each, joined in group order (columnar.md §5.6:
	// no answer depends on the core count)
	names := fp.outs.filter(!it.hidden).map(it.name)
	nchk := (ord.len + cx.chunk_rows_max - 1) / cx.chunk_rows_max
	aw := if t < nchk { t } else { nchk }
	mut chunks := []&cx.Chunk{cap: nchk}
	if aw > 1 {
		mut parts := []FaAnswerPart{len: aw}
		app := unsafe { &FaAnswerPart(parts.data) }
		fpp := &fp
		gp := &g
		fw_run(aw, fn [l, fpp, gp, answers, ord, names, nchk, aw, app] (i int) {
			unsafe {
				app[i] = fa_answer_chunks(l, fpp, gp, answers, ord, names, nchk * i / aw, nchk * (i + 1) / aw)
			}
		})
		for pt in parts {
			if !pt.ok {
				return none
			}
			chunks << pt.chunks
		}
		g_fa_answer_par_runs++
	} else {
		pt := fa_answer_chunks(l, &fp, &g, answers, ord, names, 0, nchk)
		if !pt.ok {
			return none
		}
		chunks << pt.chunks
	}
	g_fused_runs++
	g_fused_agg_runs++
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// FaAnswerPart is one worker's run of answer chunks; ok is false when a column could not be
// gathered (the comprehension then leaves the kernels, as it did when the answer was written on
// the evaluating thread).
struct FaAnswerPart {
	chunks []&cx.Chunk
	ok     bool
}

// fa_answer_chunks writes the answer's chunks [c_lo, c_hi): chunk c holds the groups
// ord[c * chunk_rows_max ..], at most chunk_rows_max of them. It reads the list, the plan, the
// groups and the folds and writes only its own chunks, so the workers share them with no lock.
fn fa_answer_chunks(l &cx.ShapedRecordList, fp &FaPlan, g &FaGroups, answers []&FaAnswer, ord []int, names []string, c_lo int, c_hi int) FaAnswerPart {
	mut chunks := []&cx.Chunk{cap: c_hi - c_lo}
	for c in c_lo .. c_hi {
		lo := c * cx.chunk_rows_max
		hi := if lo + cx.chunk_rows_max < ord.len { lo + cx.chunk_rows_max } else { ord.len }
		ch := fa_answer_chunk(l, fp, g, answers, ord, names, lo, hi) or { return FaAnswerPart{} }
		chunks << ch
	}
	return FaAnswerPart{
		chunks: chunks
		ok:     true
	}
}

// fa_sel_of is v at each of sel's indices, written by index (cx-core-code#339 S2: a `.map` appends a
// cell at a time); fa_sel_not the negation of a bool array's cells at them
@[direct_array_access]
fn fa_sel_of[T](sel []int, v []T) []T {
	mut r := []T{len: sel.len}
	for x, gi in sel {
		r[x] = v[gi]
	}
	return r
}

@[direct_array_access]
fn fa_sel_not(sel []int, v []bool) []bool {
	mut r := []bool{len: sel.len}
	for x, gi in sel {
		r[x] = !v[gi]
	}
	return r
}

// fa_answer_chunk is the answer's chunk of the groups ord[lo..hi]: each output column gathered at
// the groups' first rows (a key, a key part) or read from the folds.
fn fa_answer_chunk(l &cx.ShapedRecordList, fp &FaPlan, g &FaGroups, answers []&FaAnswer, ord []int, names []string, lo int, hi int) ?&cx.Chunk {
	nc := fp.cols.len
	sel := ord[lo..hi]
	// cx-core-code#339 S2: the per-group columns written by index (fa_sel_of), not appended by .map
	push := !fa_push_env_off && !g_fa_push_off
	rows := if push { fa_sel_of(sel, g.first) } else { sel.map(g.first[it]) }
	if push {
		stdatomic.add_u64(&g_fa_answer_ptr, 1)
	} else {
		stdatomic.add_u64(&g_fa_answer_appends, 1)
	}
	mut cols := []&cx.Column{cap: fp.outs.len}
	for oi0, o0 in fp.outs {
		if o0.hidden {
			continue
		}
		// a [?let] name's field is the output it binds
		mut oi := oi0
		mut o := o0
		for o.op == .alias {
			oi = o.a
			o = fp.outs[oi]
		}
		match o.op {
			.key {
				if !fp.tuple {
					cols << l.gather_field(fp.parts[0], rows)?
				} else {
					// a tuple key: the sequence of its parts at the group's first row
					mut ps := []&cx.Column{cap: fp.parts.len}
					for f0 in fp.parts {
						ps << l.gather_field(f0, rows)?
					}
					cols << cx.column_of_tuples(ps)?
				}
			}
			.nth {
				cols << l.gather_field(fp.parts[o.part], rows)?
			}
			.kcast {
				// each group's key part cast as the walker casts it; a cast that answers no int
				// (an error, a bigint) is the walker's
				kc := l.gather_field(fp.parts[o.part], rows)?
				mut v := []i64{len: kc.len()}
				for x in 0 .. kc.len() {
					n := cast_to_int(kc.cell(x))
					if !n.is_scalar_node() || n.scalar_kind() != .int_type || !n.scalar_value().is_int() {
						return none
					}
					v[x] = n.scalar_value().int_value()
				}
				cols << cx.column_of_ints(v)
			}
			.count {
				mut v := []i64{len: hi - lo}
				for x, gi in sel {
					v[x] = i64(g.counts[gi])
				}
				cols << cx.column_of_ints(v)
			}
			.post {
				// the values fa_post_eval made, a column of them as a record's field holds them (a
				// chunk's shape is of two keys at least: the second a filler the answer drops)
				shape := cx.mk_map_shape_strings(['v', 'w'])?
				mut b := cx.new_chunk_builder(shape)
				nul := cx.mk_null()
				for gi in sel {
					if !b.push([fp.postv[oi][gi], nul]) {
						return none
					}
				}
				ch1 := b.seal_end()
				cols << ch1.col(0)
			}
			.top {
				an := answers[oi]
				mut offs := []int{len: hi - lo + 1}
				for x, gi in sel {
					offs[x + 1] = offs[x] + an.lens[gi]
				}
				if an.flt {
					mut v := []f64{cap: offs[hi - lo]}
					for gi in sel {
						v << an.flts[gi * o.take..gi * o.take + an.lens[gi]]
					}
					cols << cx.column_of_lists(offs, cx.column_of_floats(v))
				} else {
					mut v := []i64{cap: offs[hi - lo]}
					for gi in sel {
						v << an.ints[gi * o.take..gi * o.take + an.lens[gi]]
					}
					cols << cx.column_of_lists(offs, cx.column_of_ints(v))
				}
			}
			else {
				mut col := &cx.Column(unsafe { nil })
				if o.op == .sum && fp.isum[o.col] {
					mut v := []i64{len: hi - lo}
					for x, gi in sel {
						v[x] = g.isum[gi * nc + o.col]
					}
					col = cx.column_of_ints(v)
				} else if answers[oi].flt {
					a := answers[oi]
					col = cx.column_of_floats(if push { fa_sel_of(sel, a.flts) } else { sel.map(a.flts[it]) })
				} else {
					a := answers[oi]
					col = cx.column_of_ints(if push { fa_sel_of(sel, a.ints) } else { sel.map(a.ints[it]) })
				}
				an := answers[oi]
				if an.nul.len > 0 {
					// a group of nulls only answers null (cx-core-code#263)
					col = cx.column_with_nulls(col, if push { fa_sel_not(sel, an.nul) } else { sel.map(!an.nul[it]) })
				}
				cols << col
			}
		}
	}
	ch := cx.chunk_over(names, cols, hi - lo)?
	return ch
}

// fa_null_read answers whether an output that answers null for some group (FaAnswer.nul) is read
// as anything but a record field of the answer: an [order-by] key, an arith operand, a [?str]
// hole or a sequence item.
fn fa_null_read(fp &FaPlan, answers []&FaAnswer) bool {
	mut has := []bool{len: fp.outs.len}
	mut any := false
	for oi, a in answers {
		if a.nul.any(it) {
			has[oi] = true
			any = true
		}
	}
	if !any {
		return false
	}
	if fp.isstr || fp.isseq {
		return true
	}
	root := fn [fp] (oi int) int {
		mut x := oi
		for fp.outs[x].op == .alias {
			x = fp.outs[x].a
		}
		return x
	}
	for oi in fp.order {
		if has[root(oi)] {
			return true
		}
	}
	for h in fp.having {
		if (h.a.out >= 0 && has[root(h.a.out)]) || (h.b.out >= 0 && has[root(h.b.out)]) {
			return true
		}
	}
	for o in fp.outs {
		if o.op == .arith && (has[root(o.a)] || has[root(o.b)]) {
			return true
		}
	}
	return false
}

// fa_node_at answers output oi's value for group gi as the walker binds it: a key part's cell
// (kcols, gathered at the groups' first rows), else the int or float the kernels folded.
fn fa_node_at(fp &FaPlan, g &FaGroups, answers []&FaAnswer, kcols []&cx.Column, oi int, gi int) cx.Node {
	mut x := oi
	for fp.outs[x].op == .alias {
		x = fp.outs[x].a
	}
	o := fp.outs[x]
	return match o.op {
		.key { kcols[0].cell(gi) }
		.nth { kcols[o.part].cell(gi) }
		.kcast { cast_to_int(kcols[o.part].cell(gi)) }
		else {
			if fa_out_int(fp, x) {
				cx.mk_int(fa_int_at(fp, g, answers, x, gi))
			} else {
				cx.mk_float(fa_flt_at(fp, g, answers, x, gi))
			}
		}
	}
}

// g_fa_keys_kept counts the groupings whose pairs' or sequences' key cells were gathered for the
// answer's groups alone (fused_key_kept_test.v). fa_keys_kept_env_off (CX_FUSED_KEYS_KEPT=0) and
// g_fa_keys_kept_off (a test's): every group's key cell, as before (cx-core-code#309; a
// measurement reads both).
__global g_fa_keys_kept = u64(0)
__global g_fa_keys_kept_off = false

const fa_keys_kept_env_off = os.getenv('CX_FUSED_KEYS_KEPT') == '0'

// fa_having_par_off (CX_FUSED_HAVING_PAR=0): the [where]s after a group-by are judged on the caller's
// thread whatever the number of groups (cx-core-code#309; a measurement reads both).
// fa_having_min_groups: the groups a worker judges at least
const fa_having_par_off = os.getenv('CX_FUSED_HAVING_PAR') == '0'
const fa_having_min_groups = 65536

// FaKept is the groups of one range that every [where] after the group-by keeps, in group order;
// bail when a [where] is the walker's to decide (fa_having_keeps answered -1).
struct FaKept {
	bail bool
	gs   []int
}

// fa_having_range judges the groups [lo, hi): it reads the plan, the groups and the folds and
// writes only its own list, so the workers share them with no lock.
fn fa_having_range(fp &FaPlan, g &FaGroups, answers []&FaAnswer, lo int, hi int) FaKept {
	if !fa_having_fast_env_off && !g_fa_having_fast_off {
		if fs := fa_having_fast_of(fp, g, answers) {
			return fa_having_fast_range(fs, lo, hi)
		}
	}
	mut gs := []int{cap: 64}
	for gi in lo .. hi {
		mut kept := true
		for h in fp.having {
			r := fa_having_keeps(fp, g, answers, h, gi)
			if r < 0 {
				return FaKept{
					bail: true
				}
			}
			if r == 0 {
				kept = false
				break
			}
		}
		if kept {
			gs << gi
		}
	}
	return FaKept{
		gs: gs
	}
}

// g_fa_having_fast counts the ranges of groups whose [where]s after the group-by were judged from
// their float outputs' f64 lanes (fused_having_fast_test.v). fa_having_fast_env_off
// (CX_FUSED_HAVING_FAST=0) and g_fa_having_fast_off (a test's): every group through
// fa_having_keeps, as before (cx-core-code#309; a measurement reads both).
__global g_fa_having_fast = u64(0)
__global g_fa_having_fast_off = false

const fa_having_fast_env_off = os.getenv('CX_FUSED_HAVING_FAST') == '0'

// FaHavFast is one [where] after the group-by as a float output's f64 lane `pf` (one value a
// group) against a number `lit` (on the left when `swap`), compared by `op`.
struct FaHavFast {
	pf   &f64 = unsafe { nil }
	lit  f64
	op   int
	swap bool
}

// fa_having_fast_of answers every [where] after the group-by as an FaHavFast when each compares a
// float output with a number literal — the operands fa_having_keeps would read: the output's
// value is fa_flt_at's (the alias chain's last output, answers[x].flts), an int literal its exact
// f64 — else none (an int output, two outputs, an int literal no f64 holds exactly: fa_having_keeps
// judges them, as before).
fn fa_having_fast_of(fp &FaPlan, g &FaGroups, answers []&FaAnswer) ?[]FaHavFast {
	if fp.having.len == 0 {
		return none
	}
	mut fs := []FaHavFast{cap: fp.having.len}
	for h in fp.having {
		swap := h.a.out < 0
		o := if swap { h.b } else { h.a }
		l := if swap { h.a } else { h.b }
		if o.out < 0 || l.out >= 0 || fa_out_int(fp, o.out) {
			return none
		}
		mut x := o.out
		for fp.outs[x].op == .alias {
			x = fp.outs[x].a
		}
		if fa_out_int(fp, x) || x >= answers.len || isnil(answers[x]) || answers[x].flts.len < g.n {
			return none
		}
		lit := if l.flt {
			l.fval
		} else {
			if l.ival < -fa_exact_max || l.ival > fa_exact_max {
				return none
			}
			f64(l.ival)
		}
		if lit != lit {
			return none
		}
		fs << FaHavFast{
			pf:   unsafe { &f64(answers[x].flts.data) }
			lit:  lit
			op:   h.op
			swap: swap
		}
	}
	return fs
}

// fa_having_fast_range judges the groups [lo, hi) as fa_having_range does — the [where]s in
// order, a group dropped at the first that fails, a NaN the walker's to decide (bail) — reading
// each [where]'s output from its f64 lane.
@[direct_array_access]
fn fa_having_fast_range(fs []FaHavFast, lo int, hi int) FaKept {
	mut gs := []int{cap: 64}
	for gi in lo .. hi {
		mut kept := true
		for f in fs {
			v := unsafe { f.pf[gi] }
			if v != v {
				return FaKept{
					bail: true
				}
			}
			c := if f.swap { sf_cmp_f64(f.lit, v) } else { sf_cmp_f64(v, f.lit) }
			if !sf_holds(f.op, c) {
				kept = false
				break
			}
		}
		if kept {
			gs << gi
		}
	}
	stdatomic.add_u64(&g_fa_having_fast, 1)
	return FaKept{
		gs: gs
	}
}

// fa_having_keeps answers whether group gi passes [where] h: 1 kept, 0 dropped, -1 the walker's to
// decide (a NaN, an int past 2^53 compared with a float). Two ints compare as ints; an int and a
// float, or two floats, on the one number line, exactly (node_compare's order).
fn fa_having_keeps(fp &FaPlan, g &FaGroups, answers []&FaAnswer, h FaHaving, gi int) int {
	ai := if h.a.out >= 0 { fa_out_int(fp, h.a.out) } else { !h.a.flt }
	bi := if h.b.out >= 0 { fa_out_int(fp, h.b.out) } else { !h.b.flt }
	if ai && bi {
		x := if h.a.out >= 0 { fa_int_at(fp, g, answers, h.a.out, gi) } else { h.a.ival }
		y := if h.b.out >= 0 { fa_int_at(fp, g, answers, h.b.out, gi) } else { h.b.ival }
		return if sf_holds(h.op, sf_cmp_i64(x, y)) { 1 } else { 0 }
	}
	x := fa_having_num(fp, g, answers, h.a, ai, gi) or { return -1 }
	y := fa_having_num(fp, g, answers, h.b, bi, gi) or { return -1 }
	return if sf_holds(h.op, sf_cmp_f64(x, y)) { 1 } else { 0 }
}

// fa_having_num answers operand a's number for group gi as an f64, or none for a NaN or an int no
// f64 holds exactly.
@[inline]
fn fa_having_num(fp &FaPlan, g &FaGroups, answers []&FaAnswer, a FaHavingArg, is_int bool, gi int) ?f64 {
	if is_int {
		n := if a.out >= 0 { fa_int_at(fp, g, answers, a.out, gi) } else { a.ival }
		if n < -fa_exact_max || n > fa_exact_max {
			return none
		}
		return f64(n)
	}
	x := if a.out >= 0 { fa_flt_at(fp, g, answers, a.out, gi) } else { a.fval }
	if x != x {
		return none
	}
	return x
}

// FaOrdKey is one [order-by] key's value per group: ints compared as ints (node_compare's one
// number line orders two ints by value), every other value through node_compare.
// A text key column whose every group holds a string-typed value (no null) is read as its strings
// once and compared as strings (istext): node_compare's string arm, without its number, duration
// and time-of-day probes per comparison (cx-core-code#272 q16).
struct FaOrdKey {
	ints   []i64
	nodes  []cx.Node
	strs   []string
	isint  bool
	istext bool
	desc   bool
}

fn fa_ord_key(fp &FaPlan, g &FaGroups, answers []&FaAnswer, kcols []&cx.Column, oi int, desc bool) FaOrdKey {
	mut x := oi
	for fp.outs[x].op == .alias {
		x = fp.outs[x].a
	}
	o := fp.outs[x]
	if o.op == .post {
		// a post output's values, one a group (fa_post_eval), compared as the walker's sort does
		return FaOrdKey{
			nodes: fp.postv[x]
			desc:  desc
		}
	}
	if o.op !in [.key, .nth] && fa_out_int(fp, x) {
		return FaOrdKey{
			ints:  []i64{len: g.n, init: fa_int_at(fp, g, answers, x, index)}
			isint: true
			desc:  desc
		}
	}
	kp := if o.op in [.nth, .kcast] { o.part } else { 0 }
	if o.op in [.key, .nth] && kcols[kp].kind() == .integer {
		kc := kcols[kp]
		return FaOrdKey{
			ints:  []i64{len: g.n, init: kc.int_value(index)}
			isint: true
			desc:  desc
		}
	}
	if o.op in [.key, .nth] {
		if strs := fa_ord_texts(kcols[kp], g.n) {
			g_fa_ord_text_keys++
			// cx-core-code#163 (q16): each string read as its rank among the key's distinct strings
			// (the order `<` gives them), so the sort compares ints and can pack them (fa_sort_packed)
			return FaOrdKey{
				ints:  fa_ord_ranks(strs)
				isint: true
				desc:  desc
			}
		}
	}
	return FaOrdKey{
		nodes: []cx.Node{len: g.n, init: fa_node_at(fp, g, answers, kcols, x, index)}
		desc:  desc
	}
}

// fa_ord_texts answers the n strings of key column c when each is a string-typed value — a utf8 or
// dictionary column, string-typed, with no null and no absent row — else none (the node arm decides).
fn fa_ord_texts(c &cx.Column, n int) ?[]string {
	if c.len() < n || !c.all_valid() || c.scalar_type() != .string_type {
		return none
	}
	k := c.kind()
	if k == .utf8 {
		return []string{len: n, init: c.text_at(index)}
	}
	if k == .dict {
		d := c.dictionary() or { return none }
		return []string{len: n, init: d.text_at(c.dict_index(index))}
	}
	return none
}

// fa_ord_ranks answers each of `strs`' rank among their distinct strings in the order `<` gives
// them (equal strings one rank): comparing two ranks answers what comparing the strings does.
fn fa_ord_ranks(strs []string) []i64 {
	mut ix := map[string]int{}
	mut ds := []string{}
	mut ids := []int{len: strs.len}
	for i, t in strs {
		mut j := ix[t] or { -1 }
		if j < 0 {
			j = ds.len
			ix[t] = j
			ds << t
		}
		ids[i] = j
	}
	mut by := []int{len: ds.len, init: index}
	// the comparing closure is released after the sort (fn_release, cx-core-code#330)
	by_cmp := fn [ds] (a &int, b &int) int {
		x := ds[*a]
		y := ds[*b]
		return if x < y {
			-1
		} else if x > y {
			1
		} else {
			0
		}
	}
	by.sort_with_compare(by_cmp)
	fn_release(voidptr(by_cmp))
	mut rank := []i64{len: ds.len}
	for r, j in by {
		rank[j] = r
	}
	return []i64{len: strs.len, init: rank[ids[index]]}
}

// fa_ord_bits answers the bits that hold every value 0 .. x.
fn fa_ord_bits(x u64) int {
	mut b := 0
	for b < 64 && (x >> u64(b)) != 0 {
		b++
	}
	return b
}

// fa_sort_packed sorts the group indices `ord` as fa_sort_groups does when every key is an int and
// they fit one u64 with the group's position in `ord`: each group's key is the keys' offsets from
// their least values (a descending key's from its greatest) from the most significant bits down,
// the position last, so equal keys keep their order (stable); an LSD radix sort of 11-bit digits
// orders them with no comparison. Answers false, `ord` untouched, when they do not fit.
fn fa_sort_packed(mut ord []int, keys []FaOrdKey) bool {
	n := ord.len
	mut lo := []i64{len: keys.len}
	mut hi := []i64{len: keys.len}
	mut bits := []int{len: keys.len}
	pb := fa_ord_bits(u64(n - 1))
	mut total := pb
	for ki, k in keys {
		if !k.isint {
			return false
		}
		mut a := k.ints[ord[0]]
		mut z := a
		for gi in ord {
			v := k.ints[gi]
			a = if v < a { v } else { a }
			z = if v > z { v } else { z }
		}
		lo[ki] = a
		hi[ki] = z
		bits[ki] = fa_ord_bits(u64(z) - u64(a))
		total += bits[ki]
		if total > 64 {
			return false
		}
	}
	mut x := []u64{len: n}
	for p, gi in ord {
		mut w := u64(0)
		for ki, k in keys {
			v := if k.desc { u64(hi[ki]) - u64(k.ints[gi]) } else { u64(k.ints[gi]) - u64(lo[ki]) }
			w = if bits[ki] == 0 { w } else { (w << u64(bits[ki])) | v }
		}
		x[p] = if pb == 0 { w } else { (w << u64(pb)) | u64(p) }
	}
	mut y := []u64{len: n}
	mut cnt := []int{len: 2048}
	for sh := 0; sh < total; sh += 11 {
		for i in 0 .. cnt.len {
			cnt[i] = 0
		}
		for v in x {
			cnt[int((v >> u64(sh)) & 2047)]++
		}
		mut sum := 0
		for i in 0 .. cnt.len {
			c := cnt[i]
			cnt[i] = sum
			sum += c
		}
		for v in x {
			d := int((v >> u64(sh)) & 2047)
			y[cnt[d]] = v
			cnt[d]++
		}
		unsafe {
			x, y = y, x
		}
	}
	pm := if pb == 0 { u64(0) } else { (u64(1) << u64(pb)) - 1 }
	old := ord.clone()
	for i, v in x {
		ord[i] = old[int(v & pm)]
	}
	g_fa_ord_packed++
	return true
}

// fa_ord_lt answers whether group a sorts strictly before group b — keyed_lt's reading: the first
// key that differs decides, by its direction.
@[inline]
fn fa_ord_lt(keys []FaOrdKey, a int, b int) bool {
	for k in keys {
		r := if k.isint {
			if k.ints[a] < k.ints[b] {
				-1
			} else if k.ints[a] > k.ints[b] {
				1
			} else {
				0
			}
		} else if k.istext {
			if k.strs[a] < k.strs[b] {
				-1
			} else if k.strs[a] > k.strs[b] {
				1
			} else {
				0
			}
		} else {
			node_compare(k.nodes[a], k.nodes[b])
		}
		if r == 0 {
			continue
		}
		return if k.desc { r > 0 } else { r < 0 }
	}
	return false
}

// fa_top_off (CX_FUSED_TOP=0): every group is sorted before a [limit] cuts the order
// (cx-core-code#309; a measurement reads both). fa_top_max: the largest limit the walk keeps;
// fa_top_ratio: the groups a kept group, at least, for the walk to be taken.
const fa_top_off = os.getenv('CX_FUSED_TOP') == '0'
const fa_top_max = 128
const fa_top_ratio = 8

// fa_top_ok answers whether the keys order the groups `ord` the same whatever the algorithm: an
// int or text key does; a key compared as nodes does when every group's is a float scalar that is
// no NaN, every group's an int scalar, or every group's a string (a NaN, a null or two kinds may
// compare equal to everything: the merge decides those, as before).
fn fa_top_ok(keys []FaOrdKey, ord []int) bool {
	for k in keys {
		if k.isint || k.istext {
			continue
		}
		mut kind := cx.ScalarType.invalid_type
		for gi in ord {
			nd := k.nodes[gi]
			if !nd.is_scalar_node() {
				return false
			}
			sk := nd.scalar_kind()
			if sk != .float_type && sk != .int_type && sk != .string_type {
				return false
			}
			if kind == .invalid_type {
				kind = sk
			} else if kind != sk {
				return false
			}
			if sk == .float_type {
				f := nd.scalar_value().float_value()
				if f != f {
					return false
				}
			}
		}
	}
	return true
}

// fa_top_groups answers the first `n` (1 or more, fewer than ord.len) of the groups `ord` in
// fa_sort_groups' order — the stable order by the keys — without sorting them all: one walk in
// `ord`'s order that keeps the best n so far in order. A group enters only when strictly before
// the last kept (a tie stays behind the earlier group), at the place after every kept group it is
// not strictly before — so equal keys keep `ord`'s order, as the merge's `right only when
// strictly less` does.
@[direct_array_access]
fn fa_top_groups(ord []int, keys []FaOrdKey, n int) []int {
	mut top := []int{cap: n + 1}
	for gi in ord {
		if top.len == n && !fa_ord_lt(keys, gi, top[n - 1]) {
			continue
		}
		// the first kept group gi is strictly before: every one after it is too (the kept are in
		// order), found by halving
		mut lo := 0
		mut hi := top.len
		for lo < hi {
			mid := (lo + hi) / 2
			if fa_ord_lt(keys, gi, top[mid]) {
				hi = mid
			} else {
				lo = mid + 1
			}
		}
		top.insert(lo, gi)
		if top.len > n {
			top.delete_last()
		}
	}
	return top
}

// fa_sort_groups sorts the group indices (first-appearance order) stably by the keys:
// sort_keyed_frames' bottom-up merge, the right item taken only when strictly less.
fn fa_sort_groups(mut ord []int, keys []FaOrdKey) {
	n := ord.len
	if n < 2 {
		return
	}
	if fa_sort_packed(mut ord, keys) {
		return
	}
	mut buf := []int{len: n}
	mut width := 1
	for width < n {
		mut lo := 0
		for lo < n {
			mid := if lo + width < n { lo + width } else { n }
			hi := if lo + 2 * width < n { lo + 2 * width } else { n }
			mut i := lo
			mut j := mid
			mut k := lo
			for i < mid && j < hi {
				if fa_ord_lt(keys, ord[j], ord[i]) {
					buf[k] = ord[j]
					j++
				} else {
					buf[k] = ord[i]
					i++
				}
				k++
			}
			for i < mid {
				buf[k] = ord[i]
				i++
				k++
			}
			for j < hi {
				buf[k] = ord[j]
				j++
				k++
			}
			lo = hi
		}
		for x in 0 .. n {
			ord[x] = buf[x]
		}
		width *= 2
	}
}

const fa_debug = os.getenv('CX_FA_DEBUG') != ''

// fa_pack_runs_env_off (CX_FUSED_PACK_RUNS=0) and g_fa_pack_runs_off (a test's): with the native
// kernel on (cx build --native) a packed key of many groups takes the row-list partitions
// (fa_part_groups, fa_part_fold), as before cx-core-code#309's pack_runs; the interpreted tier
// takes the run route either way (a measurement reads both).
const fa_pack_runs_env_off = os.getenv('CX_FUSED_PACK_RUNS') == '0'

__global g_fa_pack_runs_off = false

// g_fa_int_runs counts the passes whose one int key of many groups took a code and the run route
// (cx-core-code#309; a test reads it). fa_int_runs_env_off (CX_FUSED_INT_RUNS=0) and
// g_fa_int_runs_off (a test's): the row-list partitions, as before (a measurement reads both).
const fa_int_runs_env_off = os.getenv('CX_FUSED_INT_RUNS') == '0'

__global g_fa_int_runs = u64(0)
__global g_fa_int_runs_off = false

// g_fa_dict_runs counts the passes whose one dictionary key of many groups took its index as its
// code (https://github.com/cx-home/cx-core-code/issues/270 design slice 2). fa_dict_runs_env_off (CX_FUSED_DICT_RUNS=0) and
// g_fa_dict_runs_off (a test's): such a key takes the generic partition route, as before.
const fa_dict_runs_env_off = os.getenv('CX_FUSED_DICT_RUNS') == '0'

__global g_fa_dict_runs = u64(0)
__global g_fa_dict_runs_off = false

// fa_order_post_off (CX_FUSED_ORDER_POST=0): an [order-by] key the kernels do not fold leaves the
// comprehension to the grouped pass, as before cx-core-code#309's post order keys
const fa_order_post_off = os.getenv('CX_FUSED_ORDER_POST') == '0'

// fa_why names a decline's line under CX_FA_DEBUG (the differential test's diagnosis).
fn fa_why(line int) {
	if fa_debug {
		eprintln('fused_agg: declined at fused_agg.v:${line}')
	}
}

// https://github.com/cx-home/cx-core-code/issues/270 (design slice 6): g_fa_irun_count_runs — the
// count passes the hash route ran before listing its rows (fa_intern_runs; a test reads it).
// fa_irun_blocks_env_off (CX_FUSED_IRUN_BLOCKS=0) and g_fa_irun_blocks_off (a test's): the count
// pass and the list pass at counted offsets, as before (a measurement reads both).
const fa_irun_blocks_env_off = os.getenv('CX_FUSED_IRUN_BLOCKS') == '0'

__global g_fa_irun_count_runs = u64(0)
__global g_fa_irun_blocks_off = false
// g_fa_irun_block_runs: the hash route's lists written in one pass through blocks (a test reads it)
__global g_fa_irun_block_runs = u64(0)

// fa_irun_block — the entries of one block of a partition's run in a one-pass list: a range's
// slack is a partly filled block a partition (np * fa_irun_block entries, pages never written)
const fa_irun_block = 256
// https://github.com/cx-home/cx-core-code/issues/270 (design slice 6, records): g_fa_irun_rec_runs
// — the hash route's partitions folded into one 32-byte record a group (fa_irun_fold_rec: the
// partition's table IS the record array, sized once from its rows); a test reads it.
// fa_irun_recs_env_off (CX_FUSED_IRUN_RECS=0) and g_fa_irun_recs_off (a test's): today's table.
const fa_irun_recs_env_off = os.getenv('CX_FUSED_IRUN_RECS') == '0'

__global g_fa_irun_rec_runs = u64(0)
__global g_fa_irun_recs_off = false
