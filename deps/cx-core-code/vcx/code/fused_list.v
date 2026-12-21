@[has_globals]
module code

import cx
import os
import strconv
import runtime
import sync

// fused_list.v — the fused pass over a shaped record list (cx-core-code#161; cx-core-data
// cx-core-data:spec/02-working/columnar.md §5.2, §5.3).
//
// A grouped comprehension whose first generator walks a shaped record list,
//
//   [?for [in $r $d] [= $v1 $r.v1] [= $v3 $r.v3] [group-by ($r.id1, $r.id4)] REST…]
//
// runs over the list's chunks a column at a time, on one core: each binding a kernel over a
// column ($r.F reads it; [cast $r.F :int] / [cast $r.F :float] of a text column parses each
// dictionary entry once), each row's group found from its key's columns, and each column the rest
// reads through $group (for_rest_group_columns) appended to its group as the walker's columnar
// $group holds it — a column the rest only sums folds into its partial at group_sum_chunk values
// through the walker's own group_sum_partial. The groups are in first-appearance order (L94). Each
// group's representative frame is the walker's: the group's first record bound by the generator
// and run through the bindings the rest reads by the evaluator, with $count, $key (the key
// expression evaluated on that frame), the binder roster and $group bound as
// for_group_by_streamed binds them; REST then runs over those frames as it does after any
// [group-by] — a batch of frames at a time when REST holds no buffered clause.
//
// Anything outside that shape answers false before anything is evaluated (the walker runs the
// comprehension): a clause other than a plain binding before the barrier, a binding that is not
// such a kernel, a $group read that is not columnar, a chunk of items or of another key vector, a
// column that is not plain int, float or string, a null or absent cell, a cast that refuses.

const fused_list_batch = 4096

// fused_off — CX_FUSED=0 keeps every comprehension on the walker (the differential corpus runs
// both)
const fused_off = os.getenv('CX_FUSED') == '0'

// fused_name_rebound reports whether a call of `name` (an operator a kernel computes — `<`, `or`,
// `+`, `=` — or a builtin it reads — `sum`, `max`, `nth`) runs the program's own function instead:
// a [?def] of the name, or a binding whose value is a function. A binding that holds any other value
// never captures the call (eval_call_dispatch's fall-through; program-shadow-007/008), so TPC-H's
// `[= $or [$csv:rows …]]` leaves `[or …]` the builtin and the kernels may run (cx-core-code#163).
fn fused_name_rebound(name string, env &MatchEnv) bool {
	if name in env.closures {
		return true
	}
	if v := env.bind_get(name) {
		if is_fn_value(v) {
			return true
		}
		if _ := resolve_closure(v, *env) {
			return true
		}
	}
	return false
}

__global (
	// g_fused_force_off: the walker runs every comprehension (the differential test's other side)
	g_fused_force_off bool
	// g_fused_runs: the comprehensions a fused pass has answered (a test reads it)
	g_fused_runs      u64
	// g_fused_workers: the workers a fused pass over a shaped record list runs on when a test sets
	// it (0: fused_workers decides)
	g_fused_workers int
	// g_fl_fold_boxed / g_fl_fold_typed: the summed-only group column runs FlCol.fold folded
	// through the walker's group_sum_partial (each value boxed as a node) / on its own int or float
	// lane, the grouped scan's own int fold among them (fused_group_fold.v, fl_gfold_groups)
	// (a test reads them; a race between workers only miscounts, never misfolds)
	g_fl_fold_boxed u64
	g_fl_fold_typed u64
	// g_fl_sum_lanes: the summed-only float group columns a grouped pass folded in row order from
	// the chunks' lanes, no run kept per group (cx-core-code#309; a test reads it)
	g_fl_sum_lanes u64
	// g_fl_lane_splits: the grouped passes whose lane columns folded with the groups split over the
	// workers (fl_lane_split; cx-core-code#309, TPC-H q01; a test reads it); g_fl_lane_split_min: a
	// test's kept rows from which they split, 0 = fl_lane_split_rows
	// g_fl_kept_vecs: the chunk lookups and slices read for the kept rows only (fl_vec_kept;
	// cx-core-code#309, TPC-H q07, q21; a test reads it)
	g_fl_kept_vecs u64
	g_fl_lane_splits u64
	g_fl_lane_split_min i64
	// g_fa_int_maps: the [?to-map]s of an int-key grouping with an int answer that fa_int_to_map
	// answered as a lazy map with its lookup table kept; g_fl_lookup_lanes: the chunks whose lookup
	// column fl_lookup_lane probed (cx-core-code#309 piece 3; a test reads them)
	g_fa_int_maps     u64
	g_fl_lookup_lanes u64
	// g_fl_lanes_inplace: the float columns a grouped scan read in place, a chunk's lane with no
	// copy of it made (cx-core-code#309; a test reads it)
	g_fl_lanes_inplace u64
	// g_fl_steps_inplace: the float steps written into an operand that is a step's own answer, no
	// new array made for them (cx-core-code#309; a test reads it)
	g_fl_steps_inplace u64
	// g_fl_num_waste: the float or text columns fl_num_of read whole for an int fold that could
	// only decline them (cx-core-code#309; a test reads it)
	g_fl_num_waste u64
	// g_fl_lookup_direct: the chunks whose lookup column probed its table from the key column's
	// own cells, no copy of the keys and no index array a chunk (cx-core-code#309; a test reads it)
	g_fl_lookup_direct u64
)

// fused_min_rows — below it the walker's [group-by] binds $group's members whether or not
// they are read, so the fused passes leave it the comprehension
// fl_sum_lanes_off (CX_FUSED_SUM_LANES=0): the summed-only float columns keep their per-group runs
// (cx-core-code#309's fold from the chunks' lanes off; a measurement reads both)
const fl_sum_lanes_off = os.getenv('CX_FUSED_SUM_LANES') == '0'

// fl_inplace_off (CX_FUSED_LANES_INPLACE=0): a grouped scan copies every float column it reads
// (cx-core-code#309's in-place read off; a measurement reads both)
const fl_inplace_off = os.getenv('CX_FUSED_LANES_INPLACE') == '0'

// fl_step_inplace_off (CX_FUSED_STEP_INPLACE=0): every float step answers a new array
// (cx-core-code#309's write over a step's own answer off; a measurement reads both)
const fl_step_inplace_off = os.getenv('CX_FUSED_STEP_INPLACE') == '0'

// fl_num_decline_off (CX_FUSED_NUM_DECLINE=0): the int fold reads a float operand's column whole
// before it declines it, as it did (cx-core-code#309; a measurement reads both)
const fl_num_decline_off = os.getenv('CX_FUSED_NUM_DECLINE') == '0'

const fused_min_rows = 64

// g_fused_small: native code's columnar site (the 'fcomp' host, cx-private#2047) is evaluating —
// a load, a lookup map or a filtered pass-through under fused_min_rows rows is taken by its fused
// pass too, so the walker runs none of it (the TPC-H nation and region tables: 25 and 5 rows)
__global g_fused_small = false

// fused_floor — the fewest rows the load, lookup-map and select passes take: fused_min_rows, or
// one row inside native code's columnar site (g_fused_small). A [group-by] or join pass keeps
// fused_min_rows (the walker's [group-by] binds $group's members).
fn fused_floor() int {
	return if g_fused_small { 1 } else { fused_min_rows }
}

// fused_int_of is [cast TEXT :int] of a cell, as parse_int_string answers it, or none when the
// cast refuses (the walker then answers the refusal).
fn fused_int_of(s string) ?i64 {
	if s.len > 0 && s[0] > ` ` && s[s.len - 1] > ` ` {
		if v := plain_decimal_i64(s) {
			return v
		}
	}
	r := parse_int_string(s.clone())
	if is_err_value(r) || !r.is_scalar_node() || r.scalar_value().kind() != .int_kind {
		return none
	}
	return r.scalar_value().int_value()
}

// FlExpr is one value the pass computes per row: field `field` of the record ($r.F), or its
// [cast … :int] / [cast … :float]; or (cx-core-code#163) the arithmetic `op` (`+` `-` `*`) folded
// left over `kids` — fields, casts, earlier bindings' expressions, int or decimal literals (`lit`:
// the signed mantissa `lit_m` at scale `lit_s`, a decimal when `lit_dec`) — as the walker folds it
// (exact_dec_fold when an operand is a decimal, the int fold otherwise).
struct FlExpr {
	field    int
	lk       &FlLookup = unsafe { nil } // a lookup (fused_lookup.v): kids[0] its key
	slc      &FlSlice  = unsafe { nil } // a text slice (fused_slice.v): kids[0] its field
	iff      &FlCond   = unsafe { nil } // a conditional (fused_if.v): kids[0] its then, kids[1] its else
	cast_int bool
	cast_flt bool
	op       u8
	kids     []FlExpr
	lit      bool
	lit_dec  bool
	lit_m    i64
	lit_s    i32
	// lit_flt: a float literal (cx-core-code#272), its value `lit_f` (lit is set; lit_m unused)
	lit_flt bool
	lit_f   f64
	// wprod: this operand of a `+` / `-` is a product as written, `[* a … b]` (product_operand):
	// when it is a float product the walker fuses it into that step of the fold (RULING FMA-1 (a),
	// fused_arith.v); a product read from a binding's name is its own rounding, never fused
	wprod bool
}

// is_field answers whether the expression is a plain field ($r.F): the one form the aggregate
// kernels and the plan's column list read straight from a chunk.
@[inline]
fn (e &FlExpr) is_field() bool {
	return e.op == 0 && !e.lit && !e.cast_int && !e.cast_flt && isnil(e.lk) && isnil(e.slc) && isnil(e.iff)
}

// fl_fields_into marks every field the expression reads.
fn (e &FlExpr) fl_fields_into(mut read []bool) {
	if !isnil(e.iff) {
		fl_cond_fields_into(e.iff, mut read)
	}
	if e.op != 0 || !isnil(e.lk) || !isnil(e.slc) || !isnil(e.iff) {
		for k in e.kids {
			k.fl_fields_into(mut read)
		}
	} else if !e.lit {
		read[e.field] = true
	}
}

enum FlVk {
	text
	int_
	float_
	dec // a decimal128 column: each cell's signed mantissa in ints, at the column's scale
	// decx: decimals whose scale varies by row (lever 14: a conditional's branches of two scales),
	// each row's mantissa in ints at its own scale in rsc — only a group's column (FlCol.push) reads
	// one; every other reader matches .int_ / .dec and declines it (the walker answers)
	decx
	// bool_ (cx-core-code#329): a boolean column, each row 0 or 1 in ints. A key part (its image is
	// its own tag: never equal to an int's), a group's column (nodes, FlCol.push) and $first read
	// it; every arithmetic, comparison and fold reader matches .int_ / .float_ / .text and declines
	// it, as it declined the column before (the walker answers)
	bool_
}

// FlVec is one kernel's column for a chunk.
struct FlVec {
mut:
	vk    FlVk
	ints  []i64
	flts  []f64
	scale i32 // dec: the column's scale
	col   &cx.Column = unsafe { nil } // text: the column (dict or utf8), read in place
	dnode []cx.Node // text, dict: each dictionary entry's node
	lids  []int     // text, a lookup (fused_lookup.v): each row's value index into ltxt / dnode
	ltxt  []string  // text, a lookup: its values
	miss  []bool    // a lookup: the rows whose value is the walker's absent (none when empty)
	rsc   []i32     // decx: each row's scale
	// kc (cx-core-code#309 piece 148, fused_arith_kept.v): flts holds the kept rows' values, the
	// t-th for the chunk's t-th kept row, not a value a row of the chunk
	kc bool
}

// fl_dec_node is the decimal of signed mantissa `m` at `scale`, held as its fixed point (the
// cell a decimal128 column answers, cx.Column.cell).
@[inline]
fn fl_dec_node(m i64, scale i32) cx.Node {
	return cx.mk_decimal_fix(cx.DecFix{
		neg:   m < 0
		scale: scale
		mant:  if m < 0 { u64(-m) } else { u64(m) }
	})
}

struct FlPlan {
mut:
	exprs    []FlExpr // per binding clause clauses[1..barrier]
	names    []string // the binding clauses' names
	key      []FlExpr
	barrier  int
	binders  []string
	reads    bool
	col_idx  []int // the read binders (indices into binders)
	col_sum  []bool
	col_avg  []bool // per read column: [$avg] reads it too (cx-core-code#249)
	col_expr []int    // per read column: its binding clause (index into exprs)
	// cx-platform-store#93 (fused_group_fold.v): per read column, read only as [$first $group/X]
	// (col_first; col_key the key part whose vector is its own, or -1), or a summed-only plain int
	// field the scan folds into one accumulator a group (col_ifold)
	col_first []bool
	col_key   []int
	col_ifold []bool
	keys     []string // the records' key vector
	need     []bool   // per binding clause: the rest reads its name
	need_r   bool     // the rest reads the generator's binder
	bind_at  []int    // per binding clause: its position among the clauses
	where_at []int    // the [where] clauses before the barrier, by position (cx-core-code#163)
	sf       SfPlan   // their predicates, as a selection's: only the rows they keep are grouped
	cmps     []FlCmp  // the [where]s that compare lookups (fused_lookup.v), after the selection's
	cmp_at   []int    // their positions
	lookups  bool     // a binding, the key or a comparison reads a lookup or a slice (fl_has_ext)
	joins    []FlJoin // the inner [join]s before the barrier (fused_list_join.v, cx-core-code#251)
}

// fl_field_of answers the index of the field `$bind.F` reads among `keys`, or -1.
fn fl_field_of(n cx.ProgramNode, bind string, keys []string) int {
	if n !is cx.ProgramBinding {
		return -1
	}
	b := n as cx.ProgramBinding
	if b.name != bind || b.path().len != 1 || b.type_test() != '' || b.is_rest() {
		return -1
	}
	st := b.path()[0]
	if st.kind != .member || st.predicates.len > 0 || st.computed_name != '' {
		return -1
	}
	return keys.index(st.name)
}

// fl_tolerant_field_of answers the index among `keys` of the field an absent-tolerant read of the
// record `bind` walks reads — `[$map-get $bind "F"]` (the core builtin; cx-platform-store#118's
// rewrite of `$v@F` over a list some row of which lacks F) or cx-stdlib/map's `get` through its
// import alias — or -1. Over a record of a shaped list it answers the cell, a null cell null, and
// the absence `()` where the record has no F (map_native_get), never an error: so a pass may read
// it from the column and its presence bits (cx-core-code#334).
fn fl_tolerant_field_of(n cx.ProgramNode, bind string, keys []string, env &MatchEnv) int {
	gc := sp_call(n, [], 2) or { return -1 }
	if gc.name in ['map-get', '\$map-get'] {
		if fused_name_rebound('map-get', env) {
			return -1
		}
	} else if !sp_is_map_get(gc.name, env) {
		return -1
	}
	a := gc.args()[0]
	if a !is cx.ProgramBinding {
		return -1
	}
	b := a as cx.ProgramBinding
	if b.name != bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return -1
	}
	k := gc.args()[1]
	if k !is cx.ProgramLiteral {
		return -1
	}
	kl := k as cx.ProgramLiteral
	if kl.kind != .string_lit || kl.data_type() != '' {
		return -1
	}
	return keys.index(kl.str_val())
}

// fl_cast_arg answers the argument and the kind of `[cast X :int]` / `[cast X :float]`.
fn fl_cast_arg(n cx.ProgramNode) ?(cx.ProgramNode, string) {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() != 'cast' || l.slots().len != 0 || l.attrs().len != 0
		|| l.items().len != 2 {
		return none
	}
	tag := l.items()[1]
	if tag !is cx.ProgramLiteral {
		return none
	}
	t := tag as cx.ProgramLiteral
	if t.kind != .atom_lit || (t.str_val() != 'int' && t.str_val() != 'float') {
		return none
	}
	return l.items()[0], t.str_val()
}

fn fl_expr_of(e cx.ProgramNode, bind string, keys []string) ?FlExpr {
	if arg, kind := fl_cast_arg(e) {
		f := fl_field_of(arg, bind, keys)
		if f < 0 {
			return none
		}
		return FlExpr{
			field:    f
			cast_int: kind == 'int'
			cast_flt: kind == 'float'
		}
	}
	f := fl_field_of(e, bind, keys)
	if f < 0 {
		return none
	}
	return FlExpr{
		field: f
	}
}

const fl_arith_ops = ['+', '-', '*']

// fl_arith_args answers the operator and operands of `[+ X Y …]`, `[- X Y …]` or `[* X Y …]`
// (two or more operands; a unary form is the walker's).
fn fl_arith_args(n cx.ProgramNode) ?(u8, []cx.ProgramNode) {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() !in fl_arith_ops || l.slots().len != 0 || l.attrs().len != 0
		|| l.data_type() != '' || l.items().len < 2 {
		return none
	}
	return l.name()[0], l.items()
}

// fl_term_of is a binding's expression as a kernel (cx-core-code#163): a field or its cast
// (fl_expr_of), an earlier binding (`names`, whose kernels are `exprs`), or + - * of those and
// of int or decimal literals. none for anything else, and for an operator `+ - *` the program
// rebinds (`shadowed`).
fn fl_term_of(e cx.ProgramNode, bind string, keys []string, names []string, exprs []FlExpr, shadowed bool, l &cx.ShapedRecordList, env &MatchEnv) ?FlExpr {
	if x := fl_expr_of(e, bind, keys) {
		return x
	}
	if e is cx.ProgramBinding {
		b := e as cx.ProgramBinding
		// a binding, or a joined record's field (fused_list_join.v)
		j := fl_bound_index(b, names)
		if j >= 0 {
			return exprs[j]
		}
		return none
	}
	if e is cx.ProgramLiteral {
		lit := e as cx.ProgramLiteral
		if lit.kind == .int_lit {
			if lit.int_val() == min_i64 {
				return none
			}
			return FlExpr{
				lit:   true
				lit_m: lit.int_val()
			}
		}
		if lit.kind == .float_lit && lit.data_type() == '' {
			return FlExpr{
				lit:     true
				lit_flt: true
				lit_f:   lit.flt_val()
			}
		}
		if lit.kind == .decimal_lit {
			d := cx.cx_exact_fix_of_image(lit.str_val()) or { return none }
			if d.mant > u64(max_i64) || d.scale > 18 {
				return none
			}
			return FlExpr{
				lit:     true
				lit_dec: true
				lit_m:   if d.neg { -i64(d.mant) } else { i64(d.mant) }
				lit_s:   d.scale
			}
		}
	}
	// a conditional (lever 11)
	if x := fl_if_of(e, bind, keys, l, names, exprs, env, shadowed) {
		return x
	}
	// a lookup (lever 6; an operand of arithmetic since lever 15)
	if x := fl_lookup_of(e, bind, keys, l, names, exprs, env) {
		return x
	}
	if shadowed {
		return none
	}
	op, args := fl_arith_args(e)?
	mut kids := []FlExpr{cap: args.len}
	for a in args {
		k := fl_term_of(a, bind, keys, names, exprs, shadowed, l, env)?
		kids << FlExpr{
			...k
			wprod: op != `*` && k.op == `*` && product_operand(a)
		}
	}
	// a lookup inside arithmetic (lever 15): one of int or decimal values, each row whose lookup
	// misses marked missing through the fold (fl_arith_num) — a text lookup or a slice is no operand
	if kids.any(fl_has_text_ext(it)) {
		return none
	}
	return FlExpr{
		op:   op
		kids: kids
	}
}

// fl_has_text_ext reports whether kernel `e` reads a text slice or a lookup of text values: no
// arithmetic operand.
fn fl_has_text_ext(e FlExpr) bool {
	if !isnil(e.slc) || (!isnil(e.lk) && e.lk.text) {
		return true
	}
	return e.kids.any(fl_has_text_ext(it))
}

// fl_arith_reads_lookup reports whether kernel `e` is arithmetic over a lookup (lever 15): a row
// whose lookup misses is the walker's error, not its absent.
fn fl_arith_reads_lookup(e FlExpr) bool {
	return e.op != 0 && fl_has_ext(e)
}

// FlNum is an arithmetic operand over a chunk: a column of signed values (`v`) or one value for
// every row (`is_c`, `c`), an int or a decimal at `scale`; `miss` the rows whose value is missing (a
// lookup's, lever 15: their values 0, never folded), none when empty.
struct FlNum {
mut:
	dec   bool
	scale i32
	is_c  bool
	c     i64
	v     []i64
	miss  []bool
}

@[inline]
fn (n &FlNum) at(i int) i64 {
	return if n.is_c { n.c } else { n.v[i] }
}

// fl_num_of is operand `e` over chunk `ch`: an int or decimal column, a literal, or a fold; none
// for a float or text operand (the walker's float fold, its refusal) or a value past the lane.
fn fl_num_of(ch &cx.Chunk, e FlExpr) ?FlNum {
	if e.lit_flt {
		return none // a float operand: fl_arith_flt folds it
	}
	if e.lit {
		return FlNum{
			dec:   e.lit_dec
			scale: e.lit_s
			is_c:  true
			c:     e.lit_m
		}
	}
	if e.op != 0 {
		return fl_arith_num(ch, e)
	}
	if fl_num_declines(ch, e) {
		return none
	}
	v := fl_vec(ch, e)?
	// a row whose value is missing (a lookup's, or a conditional's over one) stays marked: a kept
	// row that reads it leaves the walker the comprehension (fl_scan's bail, lever 15)
	if v.vk == .int_ {
		return FlNum{
			v:    v.ints
			miss: v.miss
		}
	}
	if v.vk == .dec {
		return FlNum{
			dec:   true
			scale: v.scale
			v:     v.ints
			miss:  v.miss
		}
	}
	g_fl_num_waste++
	return none
}

// fl_num_declines answers whether fl_num_of is sure to answer none for operand `e` by its kind
// alone, before a row is read (cx-core-code#309): a float literal, a float cast, a plain float or
// text field (fl_vec would copy the float column whole — 512 KB a chunk — for fl_num_of to drop
// it), or a fold with such an operand (fl_arith_num asks every operand). A lookup, a slice and a
// conditional answer their kind only once read: false, fl_num_of reads them as before.
fn fl_num_declines(ch &cx.Chunk, e FlExpr) bool {
	if fl_num_decline_off {
		return false
	}
	if e.lit_flt {
		return true
	}
	if e.lit {
		return false
	}
	if e.op != 0 {
		for k in e.kids {
			if fl_num_declines(ch, k) {
				return true
			}
		}
		return false
	}
	if !isnil(e.lk) || !isnil(e.slc) || !isnil(e.iff) || e.cast_int {
		return false
	}
	if e.cast_flt {
		return true
	}
	c := ch.col(e.field)
	k := c.kind()
	st := c.scalar_type()
	return (k == .float64 && st == .float_type) || ((k == .dict || k == .utf8) && st == .string_type)
}

// fl_shift answers m * 10^k, or none past the i64.
@[inline]
fn fl_shift(m i64, k i32) ?i64 {
	if k == 0 || m == 0 {
		return m
	}
	if k < 0 || k >= sf_pow10.len {
		return none
	}
	return checked_mul_i64(m, sf_pow10[k])
}

// fl_arith_num folds `e.kids` left to right over the chunk's rows as the walker folds the call:
// all on the decimal fixed point when any operand is a decimal (exact_dec_fold: + and - at the
// wider scale, * at the summed scale; an int is a decimal at scale 0), the int fold otherwise.
// Every step is checked against the i64; past it, or past scale 18, none (the walker's bigint or
// its image lane answers).
fn fl_arith_num(ch &cx.Chunk, e FlExpr) ?FlNum {
	// an operand that is a float by its kind declines the fold before any operand is read
	if fl_num_declines(ch, e) {
		return none
	}
	rows := ch.rows
	mut ops := []FlNum{cap: e.kids.len}
	mut dec := false
	mut miss := []bool{}
	for k in e.kids {
		n := fl_num_of(ch, k)?
		dec = dec || n.dec
		if n.miss.len > 0 {
			if miss.len == 0 {
				miss = n.miss.clone()
			} else {
				for i in 0 .. rows {
					miss[i] = miss[i] || n.miss[i]
				}
			}
		}
		ops << n
	}
	mut acc := ops[0]
	for t in 1 .. ops.len {
		b := ops[t]
		mut sc := i32(0)
		mut sa := i32(0)
		mut sb := i32(0)
		if dec {
			if e.op == `*` {
				sc = acc.scale + b.scale
			} else {
				sc = if acc.scale > b.scale { acc.scale } else { b.scale }
				sa = sc - acc.scale
				sb = sc - b.scale
			}
			if sc > 18 {
				return none
			}
		}
		if acc.is_c && b.is_c {
			x := fl_shift(acc.c, sa)?
			y := fl_shift(b.c, sb)?
			acc = FlNum{
				dec:   dec
				scale: sc
				is_c:  true
				c:     fl_arith_step(e.op, x, y)?
			}
			continue
		}
		mut out := []i64{len: rows}
		for i in 0 .. rows {
			if miss.len > 0 && miss[i] {
				continue // a missing row's value is never read
			}
			x := fl_shift(acc.at(i), sa)?
			y := fl_shift(b.at(i), sb)?
			out[i] = fl_arith_step(e.op, x, y)?
		}
		acc = FlNum{
			dec:   dec
			scale: sc
			v:     out
		}
	}
	acc.miss = miss
	return acc
}

@[inline]
fn fl_arith_step(op u8, x i64, y i64) ?i64 {
	return match op {
		`+` { checked_add_i64(x, y) }
		`-` { checked_sub_i64(x, y) }
		else { checked_mul_i64(x, y) }
	}
}

// FlF is an operand of a float fold (fl_arith_flt): an int (`v`, or `c` for every row) or a float
// (`is_f`: `vf`, or `cf` for every row).
struct FlF {
mut:
	is_f bool
	is_c bool
	c    i64
	cf   f64
	v    []i64
	vf   []f64
	// miss: the rows whose operand reads a missing lookup value (cx-core-code#272, lever 15's
	// marking carried through the float fold; none when empty)
	miss []bool
	// own: vf is an array a float step of this fold made and nothing else holds (fl_arith_flt), so
	// the next step may write its answer over it (cx-core-code#309)
	own bool
}

@[inline]
fn (n &FlF) iat(i int) i64 {
	return if n.is_c { n.c } else { n.v[i] }
}

// fat is row i as the walker's float arithmetic reads it: an int widened to f64.
@[inline]
fn (n &FlF) fat(i int) f64 {
	if n.is_f {
		return if n.is_c { n.cf } else { n.vf[i] }
	}
	return f64(if n.is_c { n.c } else { n.v[i] })
}

// fl_flt_operand is operand `k` of a float fold over chunk `ch`: a float or int literal, field, cast
// or binding's column, or a nested fold (on the ints when it holds no float, else a float fold);
// none for a decimal (the walker refuses a decimal with a float), a text, or a value that may be
// missing (a lookup's).
fn fl_flt_operand(ch &cx.Chunk, k FlExpr, ar voidptr) ?FlF {
	if k.lit_flt {
		return FlF{
			is_f: true
			is_c: true
			cf:   k.lit_f
		}
	}
	if k.lit {
		if k.lit_dec {
			return none
		}
		return FlF{
			is_c: true
			c:    k.lit_m
		}
	}
	if k.op != 0 {
		if n := fl_arith_num(ch, k) {
			if n.dec {
				return none
			}
			return FlF{
				is_c: n.is_c
				c:    n.c
				v:    n.v
				miss: n.miss
			}
		}
		return fl_arith_flt(ch, k, ar)
	}
	// a lookup's missing rows stay marked (cx-core-code#272: a float lookup, TPC-H q9's cost):
	// a kept row that reads one leaves the walker the comprehension (fl_scan's bail)
	v := fl_vec_view(ch, k)?
	return match v.vk {
		.int_ {
			FlF{
				v:    v.ints
				miss: v.miss
			}
		}
		.float_ {
			FlF{
				is_f: true
				vf:   v.flts
				miss: v.miss
			}
		}
		else {
			none
		}
	}
}

// fl_arith_flt folds `e.kids` left to right over the chunk's rows as the walker folds + - * with a
// float operand (cx-core-code#272: TPC-H's float columns): the steps before the first float
// operand on the ints, checked against the i64 as fl_arith_num checks them; every step from it on
// in f64, an int operand widened (the walker's mixed arithmetic), one step a pass, so no step
// fuses with the next. none when no operand is a float (fl_arith_num's fold answers, or its
// refusal stands), for a decimal operand, or past the i64 in the int prefix.
fn fl_arith_flt(ch &cx.Chunk, e FlExpr, ar voidptr) ?FlF {
	rows := ch.rows
	mut ops := []FlF{cap: e.kids.len}
	for k in e.kids {
		ops << fl_flt_operand(ch, k, ar)?
	}
	if !ops.any(it.is_f) {
		return none
	}
	// a row any operand reads missing is missing in the answer (its value is never read)
	mut miss := []bool{}
	for o in ops {
		if o.miss.len > 0 {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			for i in 0 .. rows {
				if o.miss[i] {
					miss[i] = true
				}
			}
		}
	}
	// RULING FMA-1 (a): a float product written as an operand of this + / - fuses into its step
	if e.op != `*` && e.kids.any(it.wprod) {
		if vf := fl_arith_fused(ch, e, ops, ar) {
			return FlF{
				is_f: true
				vf:   vf
				miss: miss
			}
		}
	}
	mut acc := ops[0]
	for t in 1 .. ops.len {
		b := ops[t]
		if !acc.is_f && !b.is_f {
			if acc.is_c && b.is_c {
				acc = FlF{
					is_c: true
					c:    fl_arith_step(e.op, acc.c, b.c)?
				}
				continue
			}
			mut out := []i64{len: rows}
			for i in 0 .. rows {
				out[i] = fl_arith_step(e.op, acc.iat(i), b.iat(i))?
			}
			acc = FlF{
				v: out
			}
			continue
		}
		// cx-core-code#309: the step's answer is written over an operand that is a step's own answer
		// (the fold so far, or an inner fold's: nothing else holds it, and a step reads and writes
		// one row at one index) — one array a binding, not one a step; else a new array
		mut out := []f64{}
		if !fl_step_inplace_off && acc.own && acc.is_f && !acc.is_c && acc.vf.len == rows {
			out = unsafe { acc.vf }
			g_fl_steps_inplace++
		} else if !fl_step_inplace_off && b.own && b.is_f && !b.is_c && b.vf.len == rows {
			out = unsafe { b.vf }
			g_fl_steps_inplace++
		} else {
			// a worker's lane from its own block (fused_lane_arena.v; `ar` nil: an array)
			out = fl_arena_f64(ar, rows)
		}
		// cx-core-code#309: the step on raw lanes (an indexed store was a call and a copy a value):
		// each operand a float lane in place, an int lane widened, or one value for every row
		mut ta := []f64{}
		mut tb := []f64{}
		pa, ca := fl_flt_lane(&acc, rows, mut ta)
		pb, cb := fl_flt_lane(&b, rows, mut tb)
		fl_flt_step(e.op, pa, ca, pb, cb, unsafe { &f64(out.data) }, rows)
		acc = FlF{
			is_f: true
			vf:   out
			own:  true
		}
	}
	return FlF{
		is_f: true
		vf:   acc.vf
		miss: miss
		own:  acc.own
	}
}

// fl_arith_fused is the + / - fold `e` over the chunk's rows as the walker's fused_fold answers it
// (fused_arith.v, RULING FMA-1 (a)): every operand its own f64 value (`ops`: a product's rounded
// value, an int widened), a float product written as an operand (FlExpr.wprod) fused into its
// step — fma(±a, b, acc) for a later operand, fma(a, b, ±x) for the first with the next operand
// x — where a is the product's factors but the last folded in f64 and b its last factor. none
// when no written product is a float product (the unfused fold answers), or an operand declines.
fn fl_arith_fused(ch &cx.Chunk, e FlExpr, ops []FlF, ar voidptr) ?[]f64 {
	rows := ch.rows
	n := e.kids.len
	sub := e.op == `-`
	mut on := []bool{len: n}
	mut fa := []FlF{len: n}
	mut fb := []FlF{len: n}
	mut any := false
	for i, k in e.kids {
		if !k.wprod || k.op != `*` || k.kids.len < 2 {
			continue
		}
		mut fs := []FlF{cap: k.kids.len}
		for kk in k.kids {
			fs << fl_flt_operand(ch, kk, ar)?
		}
		if !fs.any(it.is_f) {
			continue // an int product: its own value
		}
		// the prefix, every factor an f64, folded from the first (product_prefix_last)
		mut a := fs[0]
		for j in 1 .. fs.len - 1 {
			mut out := fl_arena_f64(ar, rows)
			mut ta := []f64{}
			mut tb := []f64{}
			pa, ca := fl_flt_lane(&a, rows, mut ta)
			fj := fs[j]
			pb, cb := fl_flt_lane(&fj, rows, mut tb)
			fl_flt_step(`*`, pa, ca, pb, cb, unsafe { &f64(out.data) }, rows)
			a = FlF{
				is_f: true
				vf:   out
			}
		}
		fa[i] = a
		fb[i] = fs[fs.len - 1]
		on[i] = true
		any = true
	}
	if !any {
		return none
	}
	mut acc := ops[0]
	mut on0 := on[0]
	for i in 1 .. n {
		mut out := fl_arena_f64(ar, rows)
		po := unsafe { &f64(out.data) }
		mut t1 := []f64{}
		mut t2 := []f64{}
		mut t3 := []f64{}
		if on[i] {
			// the later product fuses into the fold so far (the first operand's own rounded value
			// when that was a product)
			xa := fa[i]
			xb := fb[i]
			pa, ca := fl_flt_lane(&xa, rows, mut t1)
			pb, cb := fl_flt_lane(&xb, rows, mut t2)
			pc, cc := fl_flt_lane(&acc, rows, mut t3)
			fl_fma_step(sub, pa, ca, pb, cb, false, pc, cc, po, rows)
			on0 = false
		} else if on0 {
			xa := fa[0]
			xb := fb[0]
			pa, ca := fl_flt_lane(&xa, rows, mut t1)
			pb, cb := fl_flt_lane(&xb, rows, mut t2)
			pc, cc := fl_flt_lane(&ops[i], rows, mut t3)
			fl_fma_step(false, pa, ca, pb, cb, sub, pc, cc, po, rows)
			on0 = false
		} else {
			pa, ca := fl_flt_lane(&acc, rows, mut t1)
			pb, cb := fl_flt_lane(&ops[i], rows, mut t2)
			fl_flt_step(e.op, pa, ca, pb, cb, po, rows)
		}
		acc = FlF{
			is_f: true
			vf:   out
		}
	}
	return acc.vf
}

// fl_fma_step writes fma(±a, b, ±c) over `rows` rows into `po` (nga: a negated; ngc: c negated),
// one rounding a row (fused_mul_add); a nil lane is one value for every row.
fn fl_fma_step(nga bool, pa &f64, ca f64, pb &f64, cb f64, ngc bool, pc &f64, cc f64, po &f64, rows int) {
	an := isnil(pa)
	bn := isnil(pb)
	cn := isnil(pc)
	for i in 0 .. rows {
		mut a := ca
		mut b := cb
		mut c := cc
		unsafe {
			if !an {
				a = pa[i]
			}
			if !bn {
				b = pb[i]
			}
			if !cn {
				c = pc[i]
			}
			po[i] = C.fma(if nga { -a } else { a }, b, if ngc { -c } else { c })
		}
	}
}

// fl_flt_lane is operand `n` of a float step as the walker's float arithmetic reads it (FlF.fat):
// its float lane in place, its ints widened to f64 into `tmp`, or — a nil lane — one value for
// every row.
fn fl_flt_lane(n &FlF, rows int, mut tmp []f64) (&f64, f64) {
	if n.is_c {
		return unsafe { &f64(nil) }, if n.is_f { n.cf } else { f64(n.c) }
	}
	if n.is_f {
		return unsafe { &f64(n.vf.data) }, f64(0)
	}
	tmp = []f64{len: rows}
	pt := unsafe { &f64(tmp.data) }
	pv := unsafe { &i64(n.v.data) }
	for i in 0 .. rows {
		unsafe {
			pt[i] = f64(pv[i])
		}
	}
	return pt, f64(0)
}

// fl_flt_step writes one float step, a `op` b, over `rows` rows into `po`: one IEEE operation a
// row and nothing else in the pass, so no step fuses with the next (fl_arith_flt).
fn fl_flt_step(op u8, pa &f64, ca f64, pb &f64, cb f64, po &f64, rows int) {
	an := isnil(pa)
	bn := isnil(pb)
	unsafe {
		match op {
			`+` {
				if !an && !bn {
					for i in 0 .. rows {
						po[i] = pa[i] + pb[i]
					}
				} else if an && !bn {
					for i in 0 .. rows {
						po[i] = ca + pb[i]
					}
				} else if !an {
					for i in 0 .. rows {
						po[i] = pa[i] + cb
					}
				} else {
					for i in 0 .. rows {
						po[i] = ca + cb
					}
				}
			}
			`-` {
				if !an && !bn {
					for i in 0 .. rows {
						po[i] = pa[i] - pb[i]
					}
				} else if an && !bn {
					for i in 0 .. rows {
						po[i] = ca - pb[i]
					}
				} else if !an {
					for i in 0 .. rows {
						po[i] = pa[i] - cb
					}
				} else {
					for i in 0 .. rows {
						po[i] = ca - cb
					}
				}
			}
			else {
				if !an && !bn {
					for i in 0 .. rows {
						po[i] = pa[i] * pb[i]
					}
				} else if an && !bn {
					for i in 0 .. rows {
						po[i] = ca * pb[i]
					}
				} else if !an {
					for i in 0 .. rows {
						po[i] = pa[i] * cb
					}
				} else {
					for i in 0 .. rows {
						po[i] = ca * cb
					}
				}
			}
		}
	}
}

// fl_arith_vec is arithmetic kernel `e` over chunk `ch` as a column: ints, or decimals at the
// fold's scale.
fn fl_arith_vec(ch &cx.Chunk, e FlExpr, ar voidptr) ?FlVec {
	// in a `cx build --native` executable and its training run, the arithmetic kernel (fl-arith);
	// never over a lookup, whose missing rows the C loop does not mark (lever 15)
	if !fl_has_ext(e) {
		if v := fk_arith_vec(ch, e) {
			return v
		}
	}
	n := fl_arith_num(ch, e) or {
		// cx-core-code#272: a fold with a float operand (fl_arith_flt), its missing rows marked
		r := fl_arith_flt(ch, e, ar)?
		return FlVec{
			vk:   .float_
			flts: r.vf
			miss: r.miss
		}
	}
	v := if n.is_c { []i64{len: ch.rows, init: n.c} } else { n.v }
	if n.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: n.scale
			miss:  n.miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: n.miss
	}
}

// fl_plan answers the plan of `f` over `l`.
fn fl_plan(f cx.ProgramForComp, l &cx.ShapedRecordList, mut env MatchEnv) ?FlPlan {
	c0 := f.clauses[0]
	if l.chunks.len == 0 {
		return none
	}
	// one key vector across the list's chunks, records only
	ch0 := l.chunks[0]
	if !ch0.is_records() {
		return none
	}
	k0 := ch0.keys()
	mut keys := []string{cap: k0.len}
	for e in k0 {
		if e.key_type != .string_type {
			return none
		}
		keys << e.key_value.string_value()
	}
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return none
		}
		ks := ch.keys()
		for i, e in ks {
			if e.key_type != .string_type || e.key_value.string_value() != keys[i] {
				return none
			}
		}
	}
	mut barrier := -1
	for j in 1 .. f.clauses.len {
		c := f.clauses[j]
		if c.kind == .group_by {
			barrier = j
			break
		}
		if c.kind == .filter {
			continue // a [where] before the barrier: sf_where_preds judges it below
		}
		if c.kind == .generator && c.join {
			continue // a [join]: fl_join_of plans it below
		}
		if c.kind != .binding || c.bind == '' || c.bind == '_' || c.bind == c0.bind {
			return none
		}
		if _ := c.pattern {
			return none
		}
	}
	if barrier < 0 {
		return none
	}
	// a [join] after the barrier runs in the rest, per group (for_join_frames, the walker's hash)
	// the [where]s before the barrier (cx-core-code#163): each a record field against a literal or
	// one field's and / or / not tree, as a selection's (fused_select.v), so only the rows every one
	// keeps are grouped; or (lever 6) an equality of operands one of which is a lookup (fl_cmp_of),
	// judged on the rows the selection keeps; a [where] that reads a binding is only the latter.
	// Anything else leaves the walker the comprehension.
	mut where_at := []int{}
	mut preds := []SfPred{}
	mut cmps := []FlCmp{}
	mut cmp_at := []int{}
	if f.clauses[1..barrier].any(it.kind == .filter) {
		for ops in [sf_select_ops, sf_tree_names] {
			for op in ops {
				if fused_name_rebound(op, &env) {
					return none
				}
			}
		}
	}
	mut exprs := []FlExpr{}
	mut names := []string{}
	mut bind_at := []int{}
	// an operator the program rebinds is its own function, never the kernel
	mut shadowed := false
	for op in fl_arith_ops {
		if fused_name_rebound(op, &env) {
			shadowed = true
		}
	}
	mut joins := []FlJoin{}
	mut jbinds := []string{}
	for j in 1 .. barrier {
		c := f.clauses[j]
		if c.join_on {
			continue // its [join]'s on-condition (fl_join_of)
		}
		if c.kind == .generator {
			jn := fl_join_of(f, j, barrier, c0.bind, keys, l, mut names, mut exprs, mut bind_at,
				jbinds, &env)?
			joins << jn
			jbinds << jn.bind
			continue
		}
		e := c.expr or { return none }
		if c.kind == .filter {
			if _ := c.pattern {
				return none
			}
			if !names.any(prog_reads_name(e, it)) && !jbinds.any(prog_reads_name(e, it)) {
				if ps := sf_where_preds_x([c], c0.bind, keys, l, sf_select_ops, &env, true) {
					preds << ps
					for _ in ps {
						where_at << j
					}
					continue
				}
			}
			cmps << fl_cmp_of(e, c0.bind, keys, l, names, exprs, &env)?
			cmp_at << j
			continue
		}
		bind_at << j
		mut x := FlExpr{}
		if t := fl_term_of(e, c0.bind, keys, names, exprs, shadowed, l, &env) {
			x = t
		} else {
			x = fl_lookup_of(e, c0.bind, keys, l, names, exprs, &env)?
		}
		if c.bind in names {
			return none
		}
		names << c.bind
		exprs << x
	}
	// arithmetic over a lookup (lever 15): the walker evaluates a binding for every row its clause
	// reaches and errs on a row whose lookup misses, so a [where] after the binding — whose dropped
	// rows the walker evaluated it for and the kept rows here do not hold — leaves the walker the
	// comprehension
	for jb, x in exprs {
		if fl_arith_reads_lookup(x) {
			for k in bind_at[jb] + 1 .. barrier {
				if f.clauses[k].kind == .filter {
					return none
				}
			}
		}
	}
	// a comparison with arithmetic over a lookup (cx-core-code#272, q20): the walker evaluates it
	// for every row its [where] reaches and errs on a row whose lookup misses, while the
	// selection's [where]s run before every comparison here — so none may follow it
	for k, c in cmps {
		if (!c.a.is_c && c.a.e.op != 0 && fl_arith_reads_lookup(c.a.e))
			|| (!c.b.is_c && c.b.e.op != 0 && fl_arith_reads_lookup(c.b.e)) {
			if where_at.any(it > cmp_at[k]) {
				return none
			}
		}
	}
	// the key: each item a field or its cast, a binding, an int literal, or a lookup (lever 6) — a lookup through
	// cx-stdlib/map's `get` has no effect, so it is read once per group as an inert key is
	kexpr := f.clauses[barrier].expr or { return none }
	mut kitems := [kexpr]
	if kexpr is cx.ProgramLiteral && kexpr.kind == .sequence_lit {
		if kexpr.items().len == 0 {
			return none
		}
		kitems = kexpr.items().clone()
	}
	mut key := []FlExpr{}
	for it in kitems {
		if group_key_is_inert(it) {
			if x := fl_expr_of(it, c0.bind, keys) {
				key << x
				continue
			}
		}
		// an int literal is one key for every row, so the list is one group: SQL's whole-table
		// aggregate, `[group-by 0]` (cx-platform-store#93, fused_const_key_test.v)
		if kc := fl_int_lit(it) {
			key << FlExpr{
				lit:   true
				lit_m: kc
			}
			continue
		}
		if it is cx.ProgramBinding {
			b := it as cx.ProgramBinding
			// a binding, or a joined record's field (fused_list_join.v)
			j := fl_bound_index(b, names)
			if j < 0 {
				return none
			}
			key << exprs[j]
			continue
		}
		if x := fl_lookup_of(it, c0.bind, keys, l, names, exprs, &env) {
			key << x
			continue
		}
		// a text slice (lever 10)
		key << fl_slice_of(it, c0.bind, keys, l, &env)?
	}
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	binders := for_group_binder_names(f.clauses, barrier)
	reads := for_rest_reads_name(f.clauses, barrier + 1, spec, env.state, 'group')
	mut col_idx := []int{}
	mut col_sum := []bool{}
	mut col_avg := []bool{}
	mut col_expr := []int{}
	if reads {
		ci, cs, ca, columnar := for_rest_group_columns(f.clauses, barrier + 1, spec, env.state, binders)
		if !columnar {
			return none
		}
		sum_bound := fused_name_rebound('sum', &env) || fused_name_rebound('avg', &env)
		for k, bi in ci {
			j := names.index(binders[bi])
			if j < 0 {
				return none // $group/<the generator's binder>: records per group
			}
			col_idx << bi
			col_sum << (cs[k] && !sum_bound)
			col_avg << (ca[k] && !sum_bound)
			col_expr << j
		}
	}
	mut need := []bool{len: names.len}
	for j, nm in names {
		need[j] = for_rest_reads_name(f.clauses, barrier + 1, spec, env.state, nm)
			|| prog_reads_name(kexpr, nm)
	}
	// a representative evaluates each binding it needs in its frame: so every earlier binding one
	// of those reads (a binding the key reads may read another)
	for j := names.len - 1; j >= 0; j-- {
		if !need[j] {
			continue
		}
		e := f.clauses[bind_at[j]].expr or { return none }
		for i in 0 .. j {
			if !need[i] && prog_reads_name(e, names[i]) {
				need[i] = true
			}
		}
	}
	col_first, col_key, col_ifold := fl_gfold_plan(f, barrier, spec, &env, binders, col_idx,
		col_sum, col_avg, col_expr, exprs, key, l)
	mut lookups := cmps.len > 0 || joins.len > 0
	for e in exprs {
		lookups = lookups || fl_has_ext(e) || fl_has_if(e)
	}
	for e in key {
		lookups = lookups || fl_has_ext(e) || fl_has_if(e)
	}
	return FlPlan{
		exprs:    exprs
		names:    names
		key:      key
		barrier:  barrier
		binders:  binders
		reads:    reads
		col_idx:  col_idx
		col_sum:  col_sum
		col_avg:  col_avg
		col_expr: col_expr
		col_first: col_first
		col_key:   col_key
		col_ifold: col_ifold
		keys:     keys
		need:     need
		need_r:   for_rest_reads_name(f.clauses, barrier + 1, spec, env.state, c0.bind)
		bind_at:  bind_at
		where_at: where_at
		sf:       SfPlan{
			preds: preds
			ya:    -1
			yb:    -1
		}
		cmps:     cmps
		cmp_at:   cmp_at
		lookups:  lookups
		joins:    joins
	}
}

// fl_float_of is [cast TEXT :float] of a cell, as cast_to_float answers it, or none when the
// cast refuses.
fn fl_float_of(s string) ?f64 {
	r := cast_to_float(cx.mk_string(s))
	if is_err_value(r) || !r.is_scalar_node() || r.scalar_value().kind() != .float_kind {
		return none
	}
	return r.scalar_value().float_value()
}

// fl_kept_ratio — a chunk whose [where]s keep at most one row in this many reads its lookups and
// slices for the kept rows only (fl_vec_kept).
const fl_kept_ratio = 4

// fl_kept_off (CX_FUSED_KEPT_VECS=0): every row's, as before (cx-core-code#309; a measurement
// reads both).
const fl_kept_off = os.getenv('CX_FUSED_KEPT_VECS') == '0'

// fl_vec_kept is fl_vec(ch, e) for a reader of only the rows kp[0 .. nk) — the rows the grouped
// pass's [where]s kept, in row order (kp nil: every row). A lookup of a plain int key field
// (fl_lookup_direct's case) and a text slice of a field, when the kept rows are at most one in
// fl_kept_ratio, are read for those rows alone (fl_lookup_kept, fl_slice_kept): every other row's
// cell is 0 and not missing, never read. Neither refuses for a row — a key the table does not hold
// is the row's missing mark, a slice is a text — so a row no [where] kept leaves nothing unjudged
// (cx-core-code#309: TPC-H q07's four probes and one slice of 6 M rows a chunk's 2 kept in 1,000
// read; q21's three).
fn fl_vec_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int) ?FlVec {
	return fl_vec_kept_scr(ch, e, kp, nk, unsafe { nil })
}

// fl_vec_kept_scr is fl_vec_kept for a reader that reads the vector inside the chunk's loop and
// keeps nothing of it (fl_scan's keys and comparison operands; fused_scratch.v): the kept rows'
// lookup or slice, and a plain int field's cells, are written in the worker's own arrays (`scr`;
// nil: fresh ones, as fl_vec_kept).
fn fl_vec_kept_scr(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	if !isnil(kp) && !fl_kept_off && i64(nk) * fl_kept_ratio <= ch.rows {
		if !isnil(e.lk) {
			if d := fl_lookup_kept(ch, e, kp, nk, scr) {
				return d
			}
			// a lookup of a lookup (fused_lookup_nested.v)
			if d := fl_lookup_nested_kept(ch, e, kp, nk, scr) {
				return d
			}
		} else if !isnil(e.slc) {
			if d := fl_slice_kept(ch, e, kp, nk, scr) {
				return d
			}
		}
	}
	// a map read by a tuple of int fields: the worker's arrays (fl_lookup_tuple_scr)
	if d := fl_lookup_tuple_scr(ch, e, scr) {
		return d
	}
	if d := fl_scr_int_field(ch, e, scr) {
		return d
	}
	// a joined record's field keyed by an int field (cx-platform-store#93, fused_list_join.v)
	if d := fl_join_vec_scr(ch, e, scr) {
		return d
	}
	// a dictionary text field: the worker's nodes of its dictionary (fused_scratch.v)
	if d := fl_scr_text_field(ch, e, scr) {
		return d
	}
	return fl_vec(ch, e)
}

// fl_vec_view_kept is fl_vec_view for a reader of only the rows kp[0 .. nk) (fl_vec_kept).
fn fl_vec_view_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int) ?FlVec {
	if !isnil(e.lk) || !isnil(e.slc) {
		return fl_vec_kept(ch, e, kp, nk)
	}
	return fl_vec_view(ch, e)
}

// fl_vec_view_kept_ar is fl_vec_view_kept on a worker with a lane arena (fused_lane_arena.v; `ar`
// nil: fl_vec_view_kept): arithmetic — fl_vec's own branch for it, after a lookup, a slice and a
// conditional — writes its float steps' lanes in the worker's blocks; anything else is read as
// before.
// `compact` (piece 148): the reader reads a kept-row fold by the kept row's place (FlVec.kc).
fn fl_vec_view_kept_ar(ch &cx.Chunk, e FlExpr, kp &int, nk int, ar voidptr, compact bool) ?FlVec {
	if !isnil(ar) && e.op != 0 && isnil(e.lk) && isnil(e.slc) && isnil(e.iff) {
		// a float fold over the kept rows only, when they are few (piece 129, fused_arith_kept.v)
		if v := fl_arith_kept(ch, e, kp, nk, ar, compact) {
			return v
		}
		return fl_arith_vec(ch, e, ar)
	}
	return fl_vec_view_kept(ch, e, kp, nk)
}

// fl_vec is kernel `e` over chunk `ch`, or none when a column is not one it reads.
// fl_vec_view is fl_vec for a reader that only reads the column while its chunk lives (a float
// step's operand, a grouped scan's summed or kept column: the list outlives the pass, and no
// kernel writes a column it was handed): a plain float field with no null is the column's own f64
// lane, an array over the chunk's values that owns nothing and is never grown — no 512 KB copy a
// chunk (cx-core-code#309: the heap serves one from its large spans under one lock and
// zero-fills it; TPC-H q1's scan workers spent four fifths of their time there). Every other
// operand is fl_vec's.
fn fl_vec_view(ch &cx.Chunk, e FlExpr) ?FlVec {
	if fl_inplace_off || !isnil(e.lk) || !isnil(e.slc) || !isnil(e.iff) || e.lit || e.lit_flt
		|| e.op != 0 || e.cast_int || e.cast_flt || ch.rows == 0 {
		return fl_vec(ch, e)
	}
	c := ch.col(e.field)
	if !c.all_valid() || c.kind() != .float64 || c.scalar_type() != .float_type
		|| isnil(c.values_ptr()) {
		return fl_vec(ch, e)
	}
	mut v := []f64{}
	unsafe {
		v.data = c.values_ptr()
		v.len = ch.rows
		v.cap = ch.rows
	}
	g_fl_lanes_inplace++
	return FlVec{
		vk:   .float_
		flts: v
	}
}

fn fl_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	if !isnil(e.lk) {
		return fl_lookup_vec(ch, e)
	}
	if !isnil(e.slc) {
		return fl_slice_vec(ch, e)
	}
	if !isnil(e.iff) {
		return fl_if_vec(ch, e)
	}
	// cx-core-code#245: a literal is one value for every row (a binding of a constant); it used to
	// fall through to field 0's column
	if e.lit_flt && e.op == 0 {
		return FlVec{
			vk:   .float_
			flts: []f64{len: ch.rows, init: e.lit_f}
		}
	}
	if e.lit && e.op == 0 {
		v := []i64{len: ch.rows, init: e.lit_m}
		if e.lit_dec {
			return FlVec{
				vk:    .dec
				ints:  v
				scale: e.lit_s
			}
		}
		return FlVec{
			vk:   .int_
			ints: v
		}
	}
	if e.op != 0 {
		return fl_arith_vec(ch, e, unsafe { nil })
	}
	c := ch.col(e.field)
	if !c.all_valid() {
		return none
	}
	rows := ch.rows
	k := c.kind()
	st := c.scalar_type()
	if e.cast_int || e.cast_flt {
		if (k != .dict && k != .utf8) || st != .string_type {
			return none
		}
		if e.cast_int {
			mut v := []i64{len: rows}
			if k == .dict {
				d := c.dictionary()?
				mut dv := []i64{len: d.len()}
				for x in 0 .. d.len() {
					dv[x] = fused_int_of(d.text_at(x))?
				}
				for i in 0 .. rows {
					v[i] = dv[c.dict_index(i)]
				}
			} else {
				for i in 0 .. rows {
					v[i] = fused_int_of(c.text_at(i))?
				}
			}
			return FlVec{
				vk:   .int_
				ints: v
			}
		}
		mut v := []f64{len: rows}
		if k == .dict {
			d := c.dictionary()?
			mut dv := []f64{len: d.len()}
			for x in 0 .. d.len() {
				dv[x] = fl_float_of(d.text_at(x))?
			}
			for i in 0 .. rows {
				v[i] = dv[c.dict_index(i)]
			}
		} else {
			for i in 0 .. rows {
				v[i] = fl_float_of(c.text_at(i))?
			}
		}
		return FlVec{
			vk:   .float_
			flts: v
		}
	}
	if k == .integer && st == .int_type {
		mut v := []i64{len: rows}
		for i in 0 .. rows {
			v[i] = c.int_value(i)
		}
		return FlVec{
			vk:   .int_
			ints: v
		}
	}
	if k == .float64 && st == .float_type {
		mut v := []f64{len: rows}
		if rows > 0 {
			// the column's values are one f64 lane (cx.Column.float_value reads it a cell at a time)
			unsafe { vmemcpy(v.data, c.values_ptr(), rows * int(sizeof(f64))) }
		}
		return FlVec{
			vk:   .float_
			flts: v
		}
	}
	// a decimal128 column (cx-core-data#83 row 1): each cell's two's-complement 128 bits as an
	// i64 mantissa at the column's scale; a cell past ±(2^63 − 1) leaves the walker the column
	if k == .decimal128 && st == .decimal_type {
		w := unsafe { &u64(c.values_ptr()) }
		mut v := []i64{len: rows}
		for i in 0 .. rows {
			lo := unsafe { w[2 * i] }
			hi := unsafe { w[2 * i + 1] }
			if !((hi == 0 && lo >> 63 == 0) || (hi == ~u64(0) && lo >> 63 == 1
				&& lo != u64(1) << 63)) {
				return none
			}
			v[i] = i64(lo)
		}
		return FlVec{
			vk:    .dec
			ints:  v
			scale: c.decimal_scale()
		}
	}
	// a boolean column (cx-core-code#329: SQL's GROUP BY paid): one bit a row, read as 0 / 1
	if k == .boolean && st == .bool_type {
		mut v := []i64{len: rows}
		if rows > 0 {
			bp := unsafe { &u8(c.values_ptr()) }
			if isnil(bp) {
				return none
			}
			for i in 0 .. rows {
				v[i] = i64(unsafe { bp[i >> 3] } >> u8(i & 7) & 1)
			}
		}
		return FlVec{
			vk:   .bool_
			ints: v
		}
	}
	if (k == .dict || k == .utf8) && st == .string_type {
		mut dn := []cx.Node{}
		if k == .dict {
			d := c.dictionary()?
			dn = []cx.Node{cap: d.len()}
			for x in 0 .. d.len() {
				dn << d.cell(x)
			}
		}
		return FlVec{
			vk:    .text
			col:   c
			dnode: dn
		}
	}
	return none
}

@[inline]
fn (v &FlVec) node(i int) cx.Node {
	return match v.vk {
		.int_ {
			cx.mk_int(v.ints[i])
		}
		.float_ {
			cx.mk_float(v.flts[i])
		}
		.dec {
			fl_dec_node(v.ints[i], v.scale)
		}
		.decx {
			fl_dec_node(v.ints[i], v.rsc[i])
		}
		.bool_ {
			cx.mk_bool(v.ints[i] != 0)
		}
		.text {
			if v.lids.len > 0 {
				v.dnode[v.lids[i]]
			} else if v.dnode.len > 0 {
				v.dnode[v.col.dict_index(i)]
			} else {
				v.col.cell(i)
			}
		}
	}
}

// dict_id answers row i's dictionary index of a text column read as a dictionary: a dictionary
// column's, or a text lookup's value index.
@[inline]
fn (v &FlVec) dict_id(i int) int {
	return if v.lids.len > 0 { v.lids[i] } else { v.col.dict_index(i) }
}

// fl_image_into appends row i's image of `v` to `buf`: a type tag, then the value; equal images
// are the walker's equal keys (type-strict scalars, itemwise sequences).
@[inline]
fn fl_image_into(v &FlVec, i int, mut buf []u8) {
	match v.vk {
		.int_ {
			buf << `i`
			x := u64(v.ints[i])
			for s := 0; s < 64; s += 8 {
				buf << u8(x >> u64(s))
			}
		}
		.float_ {
			buf << `f`
			x := strconv.f64_to_str_l(v.flts[i])
			buf << x.bytes()
			buf << 0
		}
		.text {
			s := if v.lids.len > 0 {
				v.ltxt[v.lids[i]]
			} else if v.dnode.len > 0 {
				v.col.dictionary() or { return }.text_at(v.col.dict_index(i))
			} else {
				v.col.text_at(i)
			}
			buf << `s`
			n := u32(s.len)
			buf << u8(n)
			buf << u8(n >> 8)
			buf << u8(n >> 16)
			buf << u8(n >> 24)
			unsafe { buf.push_many(s.str, s.len) }
		}
		.bool_ {
			// a bool is equal only to a bool (the walker's type-strict key): its own tag
			buf << `b`
			buf << u8(v.ints[i])
		}
		.dec, .decx {
			// never a key: fl_scan leaves a decimal key to the walker, whose equality decides it
		}
	}
}

// FlCol is one group's read column, held as its values' kind holds them (8 bytes an int or a
// float) until the rest reads it as nodes: the walker's columnar $group column is fl_nodes of it.
// A summed-only column folds as the walker's does: at group_sum_chunk values, counting the
// partial, the run folds into the partial through group_sum_partial.
struct FlCol {
mut:
	vk      u8 // 0 nothing yet, 1 ints, 2 floats, 3 nodes, 4 decimals (signed mantissas at `scale`)
	ints    []i64
	scale   i32
	flts    []f64
	nodes   []cx.Node
	partial cx.Node
	has_p   bool
	nfold   int // the values the partial holds (cx-core-code#249: an [$avg] column's count)
}

@[inline]
fn (c &FlCol) len() int {
	n := match c.vk {
		1, 4 { c.ints.len }
		2 { c.flts.len }
		3 { c.nodes.len }
		else { 0 }
	}

	return n + if c.has_p {
		1
	} else {
		0
	}
}

// fl_avg_nodes is a column [$avg] reads as the walker's $group holds it: the partial padded to
// the values it folded (group_avg_pad), then the run.
fn (c &FlCol) fl_avg_nodes() []cx.Node {
	ns := c.fl_nodes()
	if !c.has_p {
		return ns
	}
	return group_avg_pad(ns, c.nfold + ns.len - 1)
}

// fl_nodes is the column as the walker's $group holds it: the partial, then the run.
fn (c &FlCol) fl_nodes() []cx.Node {
	mut out := []cx.Node{cap: c.len()}
	if c.has_p {
		out << c.partial
	}
	match c.vk {
		1 {
			for x in c.ints {
				out << cx.mk_int(x)
			}
		}
		2 {
			for x in c.flts {
				out << cx.mk_float(x)
			}
		}
		4 {
			for x in c.ints {
				out << fl_dec_node(x, c.scale)
			}
		}
		3 {
			out << c.nodes
		}
		else {}
	}

	return out
}

// push appends row i of `v`; a value of another kind than the column's turns it into nodes.
@[inline]
fn (mut c FlCol) push(v &FlVec, i int) {
	want := match v.vk {
		.int_ { u8(1) }
		.float_ { u8(2) }
		.text, .bool_ { u8(3) }
		.dec, .decx { u8(4) }
	}

	// a decx row is a decimal at its own scale: a group's column of one scale keeps its mantissas,
	// and one of two scales holds the walker's decimal nodes (FlCol.want)
	c.want(want, if v.vk == .decx { v.rsc[i] } else { v.scale })
	match c.vk {
		1, 4 { c.ints << v.ints[i] }
		2 { c.flts << v.flts[i] }
		else { c.nodes << v.node(i) }
	}
}

fn (c &FlCol) fl_run_nodes() []cx.Node {
	mut out := []cx.Node{}
	match c.vk {
		1 {
			for x in c.ints {
				out << cx.mk_int(x)
			}
		}
		2 {
			for x in c.flts {
				out << cx.mk_float(x)
			}
		}
		4 {
			for x in c.ints {
				out << fl_dec_node(x, c.scale)
			}
		}
		3 {
			out << c.nodes
		}
		else {}
	}

	return out
}

// fold folds the column into its partial (the walker's group_sum_partial over [partial, run…]);
// false when the run does not fold (the walker then stops folding that column).
fn (mut c FlCol) fold(avg bool) bool {
	// cx-core-code#249: an [$avg] column folds only exact runs (decimals, bigints): an int or float
	// mean is a float left fold that the partial does not keep
	if avg && (c.vk in [1, 2] || (c.vk == 3 && !group_run_exact(c.nodes))) {
		return false
	}
	before := c.len() - if c.has_p { 1 } else { 0 }
	if c.vk == 4 && c.fold_dec() {
		c.nfold += before
		return true
	}
	if c.vk in [1, 2] && c.fold_typed() {
		c.nfold += before
		return true
	}
	if c.vk == 2 {
		// RULING SUM-270 (a): a float run is left as it is (fold_typed), never boxed for a partial
		// the walker's group_sum_partial would refuse as well
		return false
	}
	run := c.fl_nodes()
	if avg && !group_run_exact(run) {
		return false
	}
	g_fl_fold_boxed++
	pv := group_sum_partial(run) or { return false }
	c.nfold += before
	c.partial = pv
	c.has_p = true
	c.ints = []i64{}
	c.flts = []f64{}
	c.nodes = []cx.Node{}
	c.vk = 0
	return true
}

// fold_typed folds an int or float run (vk 1 / 2) into its partial on its own lane, as the walker's
// $sum over [partial, run…] answers it (eval.v 'sum'): a float run whose partial is none or a float
// is the f64 left fold from 0.0 over [partial, run…]; one whose partial is an int starts from f64 of
// it (the int lane's total promoted at the first float); an int run whose partial is none or an int
// is the checked i64 fold. No value is boxed (cx-core-code#273: at TPC-H SF1 the boxed fold through
// group_sum_partial was q1's query time). false — a partial of another kind, an int run after a
// float partial, an i64 overflow (the walker's CXER3000) — before anything changes, and fold folds
// through the walker's group_sum_partial instead.
fn (mut c FlCol) fold_typed() bool {
	mut pk := 0 // 0 no partial, 1 an int, 2 a float
	mut pi := i64(0)
	mut pf := f64(0)
	if c.has_p {
		p := c.partial
		if !p.is_scalar_node() || p.scalar_kind() == cx.ScalarType.decimal_type
			|| p.scalar_kind() == cx.ScalarType.bigint_type {
			return false
		}
		v := p.scalar_value()
		if v.kind() == .int_kind {
			pk = 1
			pi = v.int_value()
		} else if v.kind() == .float_kind {
			pk = 2
			pf = v.float_value()
		} else {
			return false
		}
	}
	if c.vk == 2 || pk == 2 {
		// RULING SUM-270 (a): a float [\$sum] adds fixed blocks of 65,536 items (sum_blocks.v), so a
		// partial standing for a float run would move the blocks' edges — the walker's
		// group_sum_partial leaves a float run as it is, and so does this
		_ = pf
		return false
	} else if c.vk == 1 {
		mut acc := pi
		for x in c.ints {
			acc = checked_add_i64(acc, x) or { return false }
		}
		c.partial = cx.mk_int(acc)
		c.ints = []i64{}
	} else {
		return false
	}
	c.has_p = true
	c.vk = 0
	g_fl_fold_typed++
	return true
}

// fold_dec folds a decimal run (vk 4) into its partial on the mantissas: the walker's $sum over
// [partial, run…] of decimals of one scale is their exact sum at that scale, each step on the
// fixed point (cx_exact_fix_add) while every prefix fits it; here every prefix is held in an i64,
// so the fold answers that same fixed point. false — a partial of another scale or kind, a scale
// past the fixed point's render, a prefix past ±(2^63 − 1) — and fold folds through the walker's
// group_sum_partial instead.
fn (mut c FlCol) fold_dec() bool {
	if c.scale < 0 || c.scale > 18 {
		return false
	}
	mut acc := i64(0)
	if c.has_p {
		p := c.partial
		if !p.is_scalar_node() || p.scalar_kind() != .decimal_type {
			return false
		}
		d := p.scalar_value().dec_fix() or { return false }
		if d.scale != c.scale || d.mant > u64(max_i64) {
			return false
		}
		acc = if d.neg { -i64(d.mant) } else { i64(d.mant) }
	}
	for x in c.ints {
		acc = checked_add_i64(acc, x) or { return false }
	}
	c.partial = fl_dec_node(acc, c.scale)
	c.has_p = true
	c.ints = []i64{}
	c.vk = 0
	return true
}

struct FlGroups {
mut:
	index  map[string]int
	counts []int
	first  []int
	cols   []FlCol // group g's read column ci at g * ncol + ci
	nkeys  int
}

// eval_for_comp_fused_list answers eval_for_comp's value of `f` run by the fused pass over a
// shaped record list, and true; or false (the walker runs it).
fn eval_for_comp_fused_list(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	if fused_off || g_fused_force_off || f.path.len > 0 || f.outer_form == .map
		|| f.yield_form == .map || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return cx.mk_null(), false
	}
	for c in f.clauses {
		match c.kind {
			.generator, .binding, .group_by, .filter, .order_by {}
			// lever 7 (cx-core-code#163): a count after the barrier truncates the answer as the walker's
			// buffered path does (apply_take_drop_post); before it, fl_plan refuses it
			.limit, .drop {}
			.take {
				if c.bind != '' {
					return cx.mk_null(), false
				}
			}
			else { return cx.mk_null(), false }
		}
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' {
		return cx.mk_null(), false
	}
	if _ := c0.pattern {
		return cx.mk_null(), false
	}
	if _ := c0.expr {
		return cx.mk_null(), false
	}
	src := c0.source or { return cx.mk_null(), false }
	if src !is cx.ProgramBinding {
		return cx.mk_null(), false
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return cx.mk_null(), false
	}
	sv := env.bind_get(sb.name) or { return cx.mk_null(), false }
	l := sv.shaped_record_list() or { return cx.mk_null(), false }
	mut fc := f
	// a [join]'s on-filter stays right after its generator (placement would move it)
	if for_comp_wants_placement(f.clauses) && !f.clauses.any(it.join) {
		fc = cx.ProgramForComp{
			...f
			clauses: planar_placed_clauses(f.clauses)
		}
	}
	mut frame := env.clone_frame_sharing_closures()
	mut p := FlPlan{}
	// the comprehension as written (placed): the record reports its clauses (fl_report_inlined)
	fw := fc
	mut inlined := false
	mut pr_w := PlanRun{}
	if p0 := fl_plan(fc, l, mut frame) {
		p = p0
	} else {
		// cx-core-code#272 (q16): a binding of a lookup only the clauses before the barrier read,
		// read where it is named (sb_inline_grouped, fused_bind_sum.v)
		fc = sb_inline_grouped(fc, l, &frame) or { return cx.mk_null(), false }
		p = fl_plan(fc, l, mut frame) or { return cx.mk_null(), false }
		// cx-core-code#283: the pass runs the comprehension without the inlined bindings; its
		// record is made against the clauses it runs and mapped back onto the clauses as written
		inlined = true
		pr_w = PlanRun{
			...pr
		}
		pr = plan_run_begin(&fc, pr_w.source, cx.mk_null())
	}
	defer {
		if inlined {
			pr = fl_report_inlined(pr_w, pr, fw, fc)
		}
	}
	// the [?to-map] source this comprehension is (g_fa_map_comp) stays it with its clauses placed
	if !isnil(g_fa_map_comp) && g_fa_map_comp == voidptr(f.clauses.data) {
		// the statement scratch's hint names that comprehension too (fused_stmt_scratch.v)
		if g_ss_comp == g_fa_map_comp {
			g_ss_comp = voidptr(fc.clauses.data)
		}
		g_fa_map_comp = voidptr(fc.clauses.data)
	}
	ncol := p.col_idx.len
	if l.len() < fused_min_rows {
		return cx.mk_null(), false
	}
	// the counts of [limit] / [take] / [drop], evaluated once before the pass as the walker's
	// buffered path evaluates them (build_for_limit_state): a count it refuses is the answer
	limit_state := build_for_limit_state(fc.clauses, mut frame) or {
		w := unwrap_guard_err(err)!
		return w, true
	}
	// a yield of the key, the count and aggregates: the aggregate kernels (fused_agg.v), which
	// read every row of their list — a grouping with [where]s before its barrier gives them the
	// rows the [where]s keep, selected and gathered first (fl_agg_filtered, cx-core-code#163 lever 12)
	// (a lookup, a slice or a conditional, levers 6–11, the kernels do not read: the grouped pass)
	if p.sf.preds.len == 0 && !p.lookups {
		if r := eval_for_comp_fused_agg(fc, &p, l, &frame) {
			fl_plan_report(mut pr, &p, l, true)
			return r, true
		}
	} else if !p.lookups || fl_cmps_plain(&p) || fl_binds_ext_only(&p) {
		if r := fl_agg_filtered(fc, &p, l, &frame) {
			fl_plan_report(mut pr, &p, l, true)
			return r, true
		}
	}
	// the groups, scanned by chunk on the workers and merged in chunk order (cx-core-code#162)
	mut g := fl_groups_of(l, &p, ncol) or { return cx.mk_null(), false }
	fl_plan_report(mut pr, &p, l, false)
	// committed: the representatives, a batch at a time when the rest holds no buffered clause
	spec := YieldSpec{
		expr:       fc.yield
		value_expr: fc.yield_value
		form:       fc.yield_form
	}
	kexpr := fc.clauses[p.barrier].expr or { return cx.mk_null(), false }
	roster := group_binders_value(p.binders)
	batch := if has_buffered_clause(fc.clauses[p.barrier + 1..]) {
		g.nkeys
	} else {
		fused_list_batch
	}
	mut results := []cx.Node{}
	mut gi := 0
	for gi < g.nkeys {
		end := if gi + batch < g.nkeys { gi + batch } else { g.nkeys }
		mut reps := []MatchEnv{cap: end - gi}
		for k in gi .. end {
			rec := l.record(g.first[k])
			mut fenv := frame.clone_frame_sharing_closures()
			bound := bind_for_item(c0, rec, g.first[k], mut fenv) or {
				v := unwrap_guard_err(err)!
				return v, true
			}
			if !bound {
				return cx.mk_null(), false
			}
			// each [join]'s name: the record the group's first row matched (fused_list_join.v)
			if p.joins.len > 0 {
				jb := fl_join_bind(p.joins, mut fenv) or {
					v := unwrap_guard_err(err)!
					return v, true
				}
				if !jb {
					return cx.mk_null(), false
				}
			}
			for j in 0 .. p.names.len {
				if !p.need[j] {
					continue
				}
				c := fc.clauses[p.bind_at[j]]
				e := c.expr or { return cx.mk_null(), false }
				v := eval_node(e, mut fenv) or {
					w := unwrap_guard_err(err)!
					return w, true
				}
				if is_err_value(v) {
					return v, true
				}
				fenv.bind_set(c.bind, v)
			}
			key := eval_node(kexpr, mut fenv) or {
				w := unwrap_guard_err(err)!
				return w, true
			}
			fenv.bind_set('count', cx.mk_int(i64(g.counts[k])))
			fenv.bind_set('key', key)
			fenv.bind_set(group_binders_bind, roster)
			if p.reads {
				mut colels := []cx.Node{cap: ncol}
				for ci, bi in p.col_idx {
					colels << cx.mk_element(cx.Element{
						name:  p.binders[bi]
						items: if p.col_avg.len > ci && p.col_avg[ci] {
						g.cols[k * ncol + ci].fl_avg_nodes()
					} else {
						g.cols[k * ncol + ci].fl_nodes()
					}
					})
					g.cols[k * ncol + ci] = FlCol{}
				}
				fenv.bind_set('group', cx.mk_element(cx.Element{
					name:  group_cols_marker
					items: colels
				}))
			}
			reps << fenv
		}
		eval_for_buffered_frames(fc.clauses, p.barrier + 1, spec, mut reps, mut results) or {
			w := unwrap_guard_err(err)!
			return w, true
		}
		gi = end
	}
	apply_take_drop_post(limit_state, mut results)
	g_fused_runs++
	if fc.clauses.any(it.join) {
		g_fused_list_join_runs++
	}
	v := for_comp_shape(fc, results) or {
		w := unwrap_guard_err(err)!
		return w, true
	}
	return v, true
}

// fl_report_inlined is the record of grouping `f0` as written (`pw`, the record the caller made)
// from the record `ri` of the comprehension the grouped pass ran, `f1`: `f0` with some bindings
// before its [group-by] inlined (sb_inline_grouped keeps every other clause, in order) — each kept
// clause's and the yield's report, each inlined binding a lookup read where it is named
// (cx-core-code#283, cx.md §cx:plan-report).
fn fl_report_inlined(pw PlanRun, ri PlanRun, f0 cx.ProgramForComp, f1 cx.ProgramForComp) PlanRun {
	mut out := PlanRun{
		...pw
		fused:   ri.fused
		cores:   ri.cores
		columns: ri.columns
		clauses: pw.clauses.clone()
	}
	if !ri.fused {
		return out
	}
	mut k := 0
	for i, c in f0.clauses {
		if c.kind == .binding && (k >= f1.clauses.len || f1.clauses[k].kind != .binding
			|| f1.clauses[k].bind != c.bind) {
			out.set(i, 'kernel', 'lookup')
			continue
		}
		if k < ri.clauses.len - 1 && i < out.clauses.len - 1 {
			out.clauses[i].ran = ri.clauses[k].ran
			out.clauses[i].kernel = ri.clauses[k].kernel
		}
		k++
	}
	if ri.clauses.len > 0 && out.clauses.len > 0 {
		yl := ri.clauses.last()
		out.clauses[out.clauses.len - 1].ran = yl.ran
		out.clauses[out.clauses.len - 1].kernel = yl.kernel
	}
	return out
}

// fl_plan_report fills the plan record (plan_report.v) of a fused pass over a list: the generator
// scans the chunks, each binding is its kernel, the group-by hashes, and the clauses after it and
// the yield run per group (row kernels) unless the aggregate kernels write the yield.
fn fl_plan_report(mut pr PlanRun, p &FlPlan, l &cx.ShapedRecordList, agg bool) {
	pr.fused = true
	pr.cores = fused_workers(l.chunks.len)
	pr.set(0, 'kernel', 'scan')
	for j, e in p.exprs {
		k := if !isnil(e.iff) {
			'if'
		} else if !isnil(e.lk) {
			'lookup'
		} else if e.op == `*` {
			'mul'
		} else if e.op == `+` {
			'add'
		} else if e.op == `-` {
			'sub'
		} else if e.cast_int {
			'cast-int'
		} else if e.cast_flt {
			'cast-float'
		} else {
			'field'
		}
		pr.set(p.bind_at[j], 'kernel', k)
	}
	for i, at in p.where_at {
		pr.set(at, 'kernel', sf_pred_kernel(p.sf.preds[i]))
	}
	for at in p.cmp_at {
		pr.set(at, 'kernel', 'filter')
	}
	// a [join]: its key column hashed to its rows, the on-filter the rows it matches
	for jn in p.joins {
		pr.set(jn.at, 'kernel', 'hash-join')
		pr.set(jn.at + 1, 'kernel', 'filter')
	}
	pr.set(p.barrier, 'kernel', 'hash-group')
	for j in p.barrier + 1 .. pr.clauses.len - 1 {
		pr.set(j, 'row-kernel', '')
	}
	if agg {
		// a [where] on the groups (cx-core-code#272): judged on the aggregates' answers
		for j in p.barrier + 1 .. pr.clauses.len - 1 {
			if pr.clauses[j].kind == 'where' {
				pr.set(j, 'kernel', 'filter')
			}
		}
		pr.set(pr.clauses.len - 1, 'kernel', 'aggregate')
	} else {
		pr.set(pr.clauses.len - 1, 'row-kernel', '')
	}
	mut read := []bool{len: p.keys.len}
	for e in p.exprs {
		e.fl_fields_into(mut read)
	}
	for e in p.key {
		e.fl_fields_into(mut read)
	}
	for pd in p.sf.preds {
		for pf in sf_pred_fields(pd) {
			read[pf] = true
		}
	}
	for c in p.cmps {
		for o in [c.a, c.b] {
			if !o.is_c {
				o.e.fl_fields_into(mut read)
			}
		}
	}
	pr.columns = []string{}
	for i, k in p.keys {
		if read[i] {
			pr.columns << k
		}
	}
}

// ── multi-core by chunk (cx-core-code#162; columnar.md §5.6) ──────────────────────────────────
//
// The chunks are split into contiguous ranges, one per worker. Each worker scans its range exactly
// as the one-core pass scans a list: its groups in first-appearance order within the range, each
// group's count, first row and read columns, the columns' values kept as read (never folded on a
// worker). The merge takes the ranges in chunk order: a group's first row is its first range's, its
// count the sum, and its columns the ranges' runs appended in chunk order, so every column holds
// the values in row order and a summed-only column folds as the one-core pass folds it — a left
// fold over the same values in the same order (decided (c) for D3, 2026-10-21: the exact left fold,
// each group folded on its own, the groups folded in parallel). No answer depends on the worker
// count: the group order, the counts, the representatives and every column are the one-core pass's.

// fl_agg_filtered answers a grouping whose [where]s precede its barrier through the aggregate kernels
// (cx-core-code#163 lever 12: TPC-H q21's [where [> $l.l_receiptdate $l.l_commitdate]] before its
// grouping by order key): when its yield is one they answer, the rows every [where] keeps are found
// on the columns as a selection finds them (fs_kept_rows), the fields the key and the bindings read
// gathered from those rows in row order into a list of their own (fj_gather_on), and the aggregate
// kernels run over it with the plan's fields renumbered — the walker's groups, in first-appearance
// order among the kept rows, and its folds over the same values in the same order. none when the
// yield is not theirs or the kept rows are too few for a fused pass (the grouped pass answers).
fn fl_agg_filtered(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, env &MatchEnv) ?cx.Node {
	// the bindings that are no plain field (cx-core-code#272, q11's [= $v [* $x.ps_supplycost
	// $x.ps_availqty]]): read over the kept rows by their kernels (fl_vec), each a column of its own,
	// when every [where] precedes them (the walker reads a binding only on the rows its [where]s keep)
	mut calc := []int{}
	for j, e in p.exprs {
		if !e.is_field() {
			if p.where_at.any(it > p.bind_at[j]) || p.cmp_at.any(it > p.bind_at[j]) {
				return none
			}
			calc << j
		}
	}
	// the key parts that read a lookup or a slice (fl_key_calc, cx-core-code#272): each read over
	// the kept rows by its kernel into a column of its own, the key part read as that field
	mut kcalc := []int{}
	for x, e in p.key {
		if !e.is_field() {
			if !fl_key_calc(e) {
				return none
			}
			kcalc << x
		}
	}
	if calc.len == 0 && kcalc.len == 0 {
		fp0 := fa_plan(f, p, l, env)?
		// cx-core-code#309 (q04's $late): a presence map of the kept rows' keys in order, read
		// on the workers with no list of kept rows (fused_pres_kept.v)
		if mv := fl_pres_kept(f, p, l, &fp0) {
			return mv
		}
		// cx-core-code#309 piece 127 (q21's $lates): a key in order among the kept rows and one
		// distinct count — the groups written from the kept rows on the workers, no list of kept
		// rows and no gather (fused_run_two_kept.v)
		if mv := fa_run_two_kept(f, p, l, env, &fp0) {
			return mv
		}
	}
	mut read := []bool{len: p.keys.len}
	for e in p.key {
		e.fl_fields_into(mut read)
	}
	for e in p.exprs {
		e.fl_fields_into(mut read)
	}
	mut m := []int{len: p.keys.len, init: -1}
	mut keys := []string{}
	mut outs := []FjOut{}
	for i, k in p.keys {
		if read[i] {
			m[i] = keys.len
			keys << k
			outs << FjOut{
				name:  k
				side:  0
				field: i
			}
		}
	}
	// cx-core-code#309: computed bindings over a list whose sample keeps more than half its rows —
	// the grouped pass's, as below, before every kept row is selected (fused_agg_sample.v)
	if (calc.len > 0 || kcalc.len > 0) && fl_agg_sample_most(l, p) {
		return none
	}
	// cx-core-code#273 slice 2: a packed key reads the list through the selection on the
	// grouping's own workers, its computed float bindings from the kept rows' vectors — no row
	// list joined, no column gathered (fused_sel_agg.v)
	if kcalc.len == 0 {
		if mv := fa_sel_agg(f, p, l, env, calc) {
			return mv
		}
	}
	rows := fs_kept_rows_cmp(l, &p.sf, p.cmps)?
	if rows.len < fused_min_rows {
		return none
	}
	// computed bindings: only over a selective [where] — kept rows past half the list are cheaper
	// grouped in place by the grouped pass's kernels than gathered and read again (q01 keeps 98 %:
	// 35 ms grouped, 55 ms gathered; q11 keeps 4 %, q15 8 %)
	if (calc.len > 0 || kcalc.len > 0) && rows.len > l.len() / 2 {
		return none
	}
	if outs.len == 1 {
		// a record shape holds two or more keys (cx.mk_map_shape): a grouping that reads its key
		// alone (q04's late lines) gathers it twice, the second under a name no field has, read by
		// nothing (the plan's fields are renumbered by m)
		outs << FjOut{
			name:  fl_pad_name(keys)
			side:  0
			field: outs[0].field
		}
	}
	g_fl_agg_gathers++
	mut lf := fj_gather_on(l, l, outs, fj_matches_of(rows, rows), true)?
	mut exprs2 := p.exprs.map(fl_remap(it, m))
	mut key2 := p.key.map(fl_remap(it, m))
	if calc.len > 0 || kcalc.len > 0 {
		// each such binding's int or float values over the gathered rows, a column named as no
		// field is, the binding read as that field
		mut names := outs.map(it.name)
		for _ in 0 .. calc.len + kcalc.len {
			names << fl_pad_name(names)
		}
		// a text key part's column: one builder over every chunk, its dictionary carried from chunk
		// to chunk (drain), so every chunk reads one dictionary or a prefix of it (fa_plan's dict key)
		mut tc := cx.new_text_columns(kcalc.len)
		// cx-core-code#309: a text lookup's key part is the lookup's indices over one dictionary
		// of its distinct texts (fused_key_dict.v)
		mut kds := []FlKeyDict{len: kcalc.len}
		// cx-core-code#270 R1: a key part that leaves its dictionary leaves it in every chunk — the
		// chunks' columns are kept until the last is sealed (judged whatever its rows), and a part
		// that left has its earlier chunks re-sealed as utf8 (as_utf8)
		mut ccols := [][]&cx.Column{cap: lf.chunks.len}
		mut tleft := []bool{len: kcalc.len}
		// cx-core-code#309: every gathered chunk's vectors read on the workers first
		// (fused_agg_calc_par.v; empty: read here, chunk after chunk)
		pre := fl_calc_vecs(lf, exprs2, key2, calc, kcalc)
		for chi, ch in lf.chunks {
			if pre.len > 0 && !pre[chi].ok {
				return none
			}
			mut cols := []&cx.Column{cap: names.len}
			for i in 0 .. outs.len {
				cols << ch.col(i)
			}
			for k, j in calc {
				mut v := FlVec{}
				if pre.len > 0 {
					v = pre[chi].cv[k]
				} else {
					v = fl_vec(ch, exprs2[j])?
				}
				// a kept row whose lookup misses: the walker's absent, its to answer
				if v.miss.any(it) {
					return none
				}
				cols << match v.vk {
					.int_ {
						cx.column_of_ints(v.ints)
					}
					.float_ {
						cx.column_of_floats(v.flts)
					}
					else {
						// a text or decimal binding (q12's priority lookup) the aggregates do not
						// read — another binding reads it as its own kernel does — is a column no
						// aggregate reads: the key's own cells
						if j in p.col_expr || p.need[j] {
							return none
						}
						ch.col(0)
					}
				}
			}
			for t, x in kcalc {
				mut v := FlVec{}
				if pre.len > 0 {
					v = pre[chi].kv[t]
				} else {
					v = fl_vec(ch, key2[x])?
				}
				// a kept row whose key reads the walker's absent: its to group
				if v.miss.any(it) {
					return none
				}
				if v.vk == .int_ && v.ints.len == ch.rows {
					cols << cx.column_of_ints(v.ints)
				} else if v.vk == .text && v.lids.len == ch.rows {
					if !kds[t].tried {
						kds[t] = fl_key_dict_of(key2[x], rows.len)
					}
					if kds[t].ok {
						kc := fl_key_dict_col(kds[t], v, ch.rows)?
						cols << kc
					} else {
						for r in 0 .. ch.rows {
							s := v.ltxt[v.lids[r]]
							tc.push(t, s.str, s.len)
						}
						cols << if chi == lf.chunks.len - 1 { tc.sealed_end(t) } else { tc.sealed(t) }
						if !tleft[t] && tc.dict_left(t) {
							tleft[t] = true
							for mut pc in ccols {
								pc[outs.len + calc.len + t] = pc[outs.len + calc.len + t].as_utf8()
							}
						}
					}
				} else {
					return none
				}
			}
			tc.drain(max_int)
			ccols << cols
		}
		mut chunks := []&cx.Chunk{cap: lf.chunks.len}
		for chi, ch in lf.chunks {
			chunks << cx.chunk_over(names, ccols[chi], ch.rows)?
		}
		lf = cx.list_of_chunks(chunks)
		for k, j in calc {
			exprs2[j] = FlExpr{
				field: outs.len + k
			}
		}
		for t, x in kcalc {
			key2[x] = FlExpr{
				field: outs.len + calc.len + t
			}
		}
		keys = names.clone()
	}
	p2 := FlPlan{
		...*p
		keys:  keys
		key:   key2
		exprs: exprs2
		sf:    SfPlan{
			ya: -1
			yb: -1
		}
		cmps:    []FlCmp{}
		cmp_at:  []int{}
		lookups: false
		// cx-core-code#309 T8 (kept_dense): the [where]s are applied — the rows are the kept
		// ones — so the plan over them carries no [where] either, and a count by a dense int key
		// (q13's by o_custkey) takes the dense route (fa_dense_ok); switch off, as before
		where_at: if fa_kept_dense_env_off || g_fa_kept_dense_off { p.where_at } else { []int{} }
	}
	return eval_for_comp_fused_agg(f, &p2, lf, env)
}

// fa_kept_dense_env_off (CX_FUSED_KEPT_DENSE=0) and g_fa_kept_dense_off (a test's): the plan
// fl_agg_filtered hands the aggregate kernels over the rows its [where]s kept carries those
// [where]s' places (where_at), so fa_dense_ok refuses it, as before cx-core-code#309 T8 (q13's
// count by o_custkey takes the int key's run route; a measurement reads both). On: it carries
// none, the [where]s being applied (fused_kept_dense_test.v).
const fa_kept_dense_env_off = os.getenv('CX_FUSED_KEPT_DENSE') == '0'

__global g_fa_kept_dense_off = false

// fl_binds_ext_only answers whether plan `p` reads lookups, slices or conditionals only in its
// bindings (q12's priority lookup and the conditionals over it): no join, no [$present] probe or
// comparison reading one, a key of fields — the bindings are read over the kept rows by
// fl_agg_filtered.
fn fl_binds_ext_only(p &FlPlan) bool {
	if p.joins.len > 0 {
		return false
	}
	for c in p.cmps {
		if c.pres || (!c.a.is_c && !c.a.e.is_field()) || (!c.b.is_c && !c.b.e.is_field()) {
			return false
		}
	}
	for e in p.key {
		if fl_has_if(e) || (fl_has_ext(e) && !fl_key_calc(e)) {
			return false
		}
	}
	return true
}

// FlPre is a lookup table fm_lookup_of made of map `mv` (the fused map pass's answer), kept with
// the map value it reads — the value is held, so its MapNode stays the one the table describes —
// and the entries' length and buffer it saw, which a later read checks.
struct FlPre {
	mv  cx.Node
	mp  voidptr
	es  voidptr
	n   int
	lk  &FlLookup = unsafe { nil }
	// a record map's source (fm_rec_table; cx-core-code#163): its field lookups' tables, lk nil
	rec &FmRec = unsafe { nil }
}

const fl_pre_max = 8

__global g_fl_pre = []FlPre{}
__global g_fl_pre_mu = sync.new_mutex()
// g_fl_pre_hits counts the lookups answered by a table fl_pre_put kept (fused_pre_lookup_test.v)
__global g_fl_pre_hits = u64(0)

// g_fl_shaped_fields counts the record fields fl_record_field read by the record's shape position,
// no entry view made (fused_record_field_test.v)
__global g_fl_shaped_fields = u64(0)

// g_fl_ckey_scans counts the compound keys fl_lookup_table read from their canonical image of ints
// without parsing a node (fl_int_tuple_image; fused_ckey_scan_test.v)
__global g_fl_ckey_scans = u64(0)

// fl_pre_put keeps `lk` as map `mv`'s table (the last fl_pre_max maps).
fn fl_pre_put(mv cx.Node, lk &FlLookup) {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return
	}
	mn := mv.map_node()
	// the node's own `es`, never entries(): a lazy map's (cx-core-code#272) carries no data until a
	// read needs its entries, and the table is what spares the kernels that read
	es := mn.es
	g_fl_pre_mu.lock()
	if g_fl_pre.len >= fl_pre_max {
		g_fl_pre.delete(0)
	}
	g_fl_pre << FlPre{
		mv: mv
		mp: voidptr(mn)
		es: voidptr(es.data)
		n:  es.len
		lk: lk
	}
	g_fl_pre_mu.unlock()
}

// fl_pre_put_rec keeps `z` as record map `mv`'s source (the last fl_pre_max maps, fl_pre_put's).
fn fl_pre_put_rec(mv cx.Node, z &FmRec) {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return
	}
	mn := mv.map_node()
	es := mn.es
	g_fl_pre_mu.lock()
	if g_fl_pre.len >= fl_pre_max {
		g_fl_pre.delete(0)
	}
	g_fl_pre << FlPre{
		mv:  mv
		mp:  voidptr(mn)
		es:  voidptr(es.data)
		n:   es.len
		rec: z
	}
	g_fl_pre_mu.unlock()
}

// fl_pre_put_rec_pres keeps `z` as lazy record map `mv`'s source and `lk` as its presence table in
// one place of the last fl_pre_max maps (cx-core-code#309: fused_map.v's lazy record map).
fn fl_pre_put_rec_pres(mv cx.Node, z &FmRec, lk &FlLookup) {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return
	}
	mn := mv.map_node()
	es := mn.es
	g_fl_pre_mu.lock()
	if g_fl_pre.len >= fl_pre_max {
		g_fl_pre.delete(0)
	}
	g_fl_pre << FlPre{
		mv:  mv
		mp:  voidptr(mn)
		es:  voidptr(es.data)
		n:   es.len
		lk:  lk
		rec: z
	}
	g_fl_pre_mu.unlock()
}

// fl_pre_rec_find answers the record source fl_pre_put_rec kept for map `mv`, or none.
fn fl_pre_rec_find(mv cx.Node) ?&FmRec {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return none
	}
	mn := mv.map_node()
	es := mn.es
	g_fl_pre_mu.lock()
	defer {
		g_fl_pre_mu.unlock()
	}
	for e in g_fl_pre {
		// a lazy record map kept with no data matches after a read published its entries
		if !isnil(e.rec) && e.mp == voidptr(mn) && (e.es == voidptr(es.data) || e.es == unsafe { nil })
			&& e.n == es.len {
			return e.rec
		}
	}
	return none
}

// fl_pre_peek is fl_pre_find with no hit counted: a reader that asks only what the table holds.
fn fl_pre_peek(mv cx.Node) ?&FlLookup {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return none
	}
	mn := mv.map_node()
	es := mn.es
	g_fl_pre_mu.lock()
	defer {
		g_fl_pre_mu.unlock()
	}
	for e in g_fl_pre {
		if !isnil(e.lk) && e.mp == voidptr(mn) && (e.es == voidptr(es.data) || e.es == unsafe { nil })
			&& e.n == es.len {
			return e.lk
		}
	}
	return none
}

// fl_pre_find answers the table fl_pre_put kept for map `mv`, or none.
fn fl_pre_find(mv cx.Node) ?&FlLookup {
	if !mv.is_map_node() || mv.map_is_shaped() {
		return none
	}
	mn := mv.map_node()
	es := mn.es
	mut lk := &FlLookup(unsafe { nil })
	g_fl_pre_mu.lock()
	for e in g_fl_pre {
		// a lazy map kept with no data matches after a read published its entries
		if !isnil(e.lk) && e.mp == voidptr(mn) && (e.es == voidptr(es.data) || e.es == unsafe { nil })
			&& e.n == es.len {
			g_fl_pre_hits++
			lk = e.lk
			break
		}
	}
	g_fl_pre_mu.unlock()
	if isnil(lk) {
		return none
	}
	// cx-core-code#309 piece 87: a text value map's row table has its text table made for a
	// kernel's read (fm_lookup_of's, as before the row table); none where it cannot be
	if !isnil(lk.trow) && !fl_text_rows_fill(lk) {
		return none
	}
	return lk
}

// fl_key_calc answers whether key part `e` is one fl_agg_filtered reads over the kept rows into a
// column of its own (cx-core-code#272: q08's year, q09's nation and year, q16's part fields, q22's
// code): a lookup of an int field or of a binding of one (no presence probe), or a text slice of a
// field — an int or a text each kept row reads, the aggregate kernels' key column.
fn fl_key_calc(e FlExpr) bool {
	if !isnil(e.lk) {
		return !e.lk.pres && isnil(e.lk.jk) && e.kids.all(it.is_field() || fl_key_calc(it))
	}
	if !isnil(e.slc) {
		return e.kids.len == 1 && e.kids[0].is_field()
	}
	return false
}

// fl_pad_name answers a field name none of `keys` is.
fn fl_pad_name(keys []string) string {
	mut n := ' pad'
	for keys.contains(n) {
		n += '_'
	}
	return n
}

// fl_cmps_plain answers whether plan `p` is marked as reading lookups only for comparisons of two
// fields or a field and a literal (lever 9; cx-core-code#272, q21's [where [> $l.l_receiptdate
// $l.l_commitdate]]): no join, no [$present] probe, no binding or key part that reads a lookup, a
// slice or a conditional — the rows such comparisons keep are found on the columns
// (fs_kept_rows_cmp) and the aggregate kernels read them as fl_agg_filtered gives them any kept rows.
fn fl_cmps_plain(p &FlPlan) bool {
	if p.cmps.len == 0 || p.joins.len > 0 {
		return false
	}
	for c in p.cmps {
		if c.pres || (!c.a.is_c && !c.a.e.is_field()) || (!c.b.is_c && !c.b.e.is_field()) {
			return false
		}
	}
	for e in p.exprs {
		if fl_has_ext(e) || fl_has_if(e) {
			return false
		}
	}
	for e in p.key {
		if fl_has_ext(e) || fl_has_if(e) {
			return false
		}
	}
	return true
}

// fl_remap is kernel `e` with each field it reads renumbered by `m` (old index -> new): a field, a
// cast, a literal, arithmetic, and (cx-core-code#272) a lookup's key parts, a slice's text and a
// conditional's condition and branches.
fn fl_remap(e FlExpr, m []int) FlExpr {
	if !isnil(e.iff) {
		// a conditional (cx-core-code#272, q12's bindings): its condition's operands and its
		// branches renumbered; the condition tree is the expression's own copy
		c := fl_remap_cond(e.iff, m)
		return FlExpr{
			...e
			iff:  &c
			kids: e.kids.map(fl_remap(it, m))
		}
	}
	if e.op != 0 || !isnil(e.lk) || !isnil(e.slc) {
		// arithmetic, a lookup's key parts, a slice's text: its kids renumbered (the lookup's map
		// and the slice's bounds are not fields)
		return FlExpr{
			...e
			kids: e.kids.map(fl_remap(it, m))
		}
	}
	if e.lit {
		return e
	}
	return FlExpr{
		...e
		field: m[e.field]
	}
}

// fl_remap_cond is condition `c` with every field its operands read renumbered by `m`.
fn fl_remap_cond(c &FlCond, m []int) FlCond {
	if c.op == 0 {
		mut leaf := c.leaf
		if !leaf.a.is_c {
			leaf = FlCmp{
				...leaf
				a: FlOperand{
					...leaf.a
					e: fl_remap(leaf.a.e, m)
				}
			}
		}
		if !leaf.b.is_c {
			leaf = FlCmp{
				...leaf
				b: FlOperand{
					...leaf.b
					e: fl_remap(leaf.b.e, m)
				}
			}
		}
		return FlCond{
			...*c
			leaf: leaf
		}
	}
	return FlCond{
		...*c
		kids: c.kids.map(fl_remap_cond(&it, m))
	}
}

// fused_workers_env — CX_FUSED_WORKERS sets the worker count (the core-count corpus runs 1, 4, 8, 28)
const fused_workers_env = os.getenv('CX_FUSED_WORKERS').int()

fn fused_workers(nchunks int) int {
	mut t := if g_fused_workers > 0 {
		g_fused_workers
	} else if fused_workers_env > 0 {
		fused_workers_env
	} else {
		mut n := runtime.nr_cpus()
		if n > 16 {
			n = 16
		}
		n
	}
	if t > nchunks {
		t = nchunks
	}
	if t < 1 {
		t = 1
	}
	return t
}

// FlPart is one worker's range: its groups (key image, count, first row) and their read columns,
// unfolded. bail: a chunk the fused pass declines (the walker runs the comprehension).
struct FlPart {
mut:
	bail   bool
	keys   []string
	index  map[string]int
	counts []int
	first  []int
	cols   []FlCol // group g's read column ci at g * ncol + ci
	// cx-core-code#309: the summed-only float columns keep no run per group — each chunk leaves
	// its lane and its kept rows' groups (runs), folded in row order when the ranges merge
	// (fl_lane_fold). lane[ci]: 0 no chunk yet, 1 the column's chunks are in `runs`, 2 its values
	// are in `cols` (a chunk whose column was not a float lane: lanes_to_cols moved the others)
	runs []FlRun
	lane []u8
	// cx-platform-store#93 (fused_group_fold.v): the folded int columns' accumulators (group g's
	// column ci at g * ncol + ci), a fold that must decline (an i64 prefix past its range), and the
	// chunks whose first-only column was read off the key's vector
	facc   []FlIAcc
	fdecl  bool
	kreuse int
}

// FlRun is one scanned chunk for the summed-only float columns: its kept rows' groups, in row
// order, and each such column's float lane over the chunk's rows.
struct FlRun {
mut:
	nk   int
	gid  []int   // each kept row's group, the range's own numbering
	sel  []int   // each kept row's index in the chunk; none when every row is kept
	vals [][]f64 // per read column: the chunk's lane (none: the column is not folded from lanes)
}

// lanes_to_cols appends column ci's lanes to its groups' runs, value by value in row order — what
// FlCol.push would have appended chunk by chunk — and leaves the column on the run path.
fn (mut g FlPart) lanes_to_cols(ci int, ncol int) {
	for mut r in g.runs {
		if r.vals[ci].len == 0 {
			continue
		}
		v := r.vals[ci]
		for t in 0 .. r.nk {
			i := if r.sel.len > 0 { r.sel[t] } else { t }
			mut c := unsafe { &g.cols[r.gid[t] * ncol + ci] }
			c.want(2, 0)
			if c.vk == 2 {
				c.flts << v[i]
			} else {
				c.nodes << cx.mk_float(v[i])
			}
		}
		r.vals[ci] = []f64{}
	}
	g.lane[ci] = 2
}

// fl_lane_fold folds summed-only float column ci of every range, in chunk and row order, into one
// f64 a group: the walker's [$sum] over the group's values, an f64 left fold from 0.0 (FlCol.
// fold_typed folds the same sequence a run at a time). Each group's column is that partial alone.
fn fl_lane_fold(parts []FlPart, gmaps [][]int, ncol int, ci int, counts []int, out &FlCol) {
	nkeys := counts.len
	// RULING SUM-270 (a): each group's floats in fixed blocks of 65,536 (sum_blocks.v)
	mut acc := new_fblock_sums(nkeys)
	for pi, pt in parts {
		pg := unsafe { &int(gmaps[pi].data) }
		for r in pt.runs {
			if r.vals[ci].len == 0 {
				continue
			}
			pv := unsafe { &f64(r.vals[ci].data) }
			pr := unsafe { &int(r.gid.data) }
			if r.sel.len > 0 {
				ps := unsafe { &int(r.sel.data) }
				for t in 0 .. r.nk {
					unsafe {
						acc.add(pg[pr[t]], pv[ps[t]])
					}
				}
			} else {
				for t in 0 .. r.nk {
					unsafe {
						acc.add(pg[pr[t]], pv[t])
					}
				}
			}
		}
	}
	for gi in 0 .. nkeys {
		unsafe {
			out[gi * ncol + ci] = FlCol{
				has_p:   true
				partial: cx.mk_float(acc.sum(gi))
				nfold:   counts[gi]
			}
		}
	}
	g_fl_sum_lanes++
}

// fl_gkey_span — the most indices the key kernel's group map holds for a chunk (the product of
// the key parts' dictionary sizes)
const fl_gkey_span = 4096

// fl_scan scans chunks [c_lo, c_hi) of `l`, whose first row is row0. `ks` (cx-core-code#273
// P3r, an &FlKeep; nil: none): the pass is the streamed fold's pass 1 — the columns ks.dcols marks are not
// read here (pass 2 reads them, fl_stream_fold), and each chunk's kept rows and their groups go
// to ks; a range that opens more than fl_stream_keys_max groups stops (ks.over).
fn fl_scan(l &cx.ShapedRecordList, p &FlPlan, ncol int, c_lo int, c_hi int, row0 int, ksp voidptr) FlPart {
	mut g := FlPart{}
	mut ks := unsafe { &FlKeep(ksp) }
	mut img := []u8{cap: 64}
	mut sel := []int{}
	mut kcs := []int{} // piece 148: the read columns whose kept-row fold is compact (FlVec.kc)
	// the grouped pass's kernel (cx-core-code#169, fused_kernel fk_gsum_chunk): each kept row's
	// group, the folded columns' partials per (group, column), the touched flags and list
	mut kg := []int{}
	mut kacc := []i64{}
	mut khit := []u8{}
	mut ktl := []int{}
	mut kin := []bool{len: ncol}
	mut kvp := []voidptr{cap: ncol}
	mut kraw := []bool{len: ncol} // per read column: a decimal128 column the sum kernel reads in place
	mut kvr := []bool{cap: ncol}
	// cx-core-code#309: per read column, this chunk's lane is kept for the fold (dirc), or its
	// values are not appended to the groups' runs by the V loops (skip: dirc, or the sum kernel's)
	mut dirc := []bool{len: ncol}
	mut skip := []bool{len: ncol}
	g.lane = []u8{len: ncol}
	// cx-platform-store#93: the columns folded in the scan, never appended row by row
	gfc, nf := fl_gfold_cols(p, ncol)
	// cx-core-code#309: the keys' and the comparison operands' vectors are this worker's own,
	// handed from chunk to chunk (fused_scratch.v), carved from a mapping of its own that is
	// released with the range (piece 140, scr_arena)
	scr := fl_scr_of()
	defer {
		fl_scr_release(scr)
	}
	// and its dictionaries' keep tables are made once for the range (fused_dict_tab.v)
	mut sftabs := sf_tabs_of()
	// the read columns' float steps write their lanes in the worker's own blocks
	// (fused_lane_arena.v)
	lar := fl_arena_of()
	// cx-core-code#273 P3r: the per-row scratch (sel, kg) is made once at the range's largest
	// chunk — not again each time a chunk keeps more rows than any before it (a ratchet whose
	// heap bytes grew with the chunks)
	mut rleft := 0
	mut rmax := 0
	for k in c_lo .. c_hi {
		rleft += l.chunks[k].rows
		if l.chunks[k].rows > rmax {
			rmax = l.chunks[k].rows
		}
	}
	mut row := row0
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		rows := ch.rows
		fl_scr_reset(scr)
		fl_arena_chunk(lar, rows, rleft)
		rleft -= rows
		// the rows the [where]s before the barrier keep, by the selection's kernels (sf_keep_col;
		// cx-core-code#163); every row when there is none
		mut nk := rows
		mut kp := &int(unsafe { nil })
		if p.sf.preds.len > 0 {
			scols := sf_cols_of_t(ch, &p.sf, mut sftabs) or {
				g.bail = true
				return g
			}
			if sel.len < rows {
				sel = []int{len: rmax}
			}
			kp = unsafe { &int(sel.data) }
			mut bad := 0
			for k in 0 .. scols.len {
				nk = sf_keep_col(unsafe { &scols[k] }, kp, nk, k == 0, mut &bad)
			}
			if bad != 0 {
				g.bail = true
				return g
			}
			nk = sf_keep_ors(ch, &p.sf, kp, nk, scols.len == 0) or {
				g.bail = true
				return g
			}
		}
		// (cx-core-code#309: judged before any vector is read, so a lookup or a slice the kept rows
		// alone read probes only those — fl_vec_kept)
		mut kv := []FlVec{cap: p.key.len}
		for e in p.key {
			v := fl_vec_kept_scr(ch, e, kp, nk, scr) or {
				g.bail = true
				return g
			}
			if v.vk == .float_ || v.vk == .dec || v.vk == .decx {
				// a float or decimal key: its equality is the walker's to decide
				g.bail = true
				return g
			}
			kv << v
		}
		mut cv := []FlVec{cap: ncol}
		for ci, j in p.col_expr {
			// cx-platform-store#93: a folded int column is read in place by the fold (fl_gfold_add);
			// a first-only column that is a key part is the key's vector (fused_group_fold.v)
			if p.col_ifold.len > ci && p.col_ifold[ci] {
				kraw[ci] = false
				cv << FlVec{
					vk: .int_
				}
				continue
			}
			if p.col_key.len > ci && p.col_key[ci] >= 0 {
				kraw[ci] = false
				cv << kv[p.col_key[ci]]
				g.kreuse++
				continue
			}
			// P3r: a column pass 2 folds is not read in pass 1
			if !isnil(ks) && ks.dcols[ci] {
				kraw[ci] = false
				cv << FlVec{
					vk: .float_
				}
				continue
			}
			// in a `cx build --native` executable and its training run, a summed-only decimal128
			// field is left in its chunk column: the sum kernel reads its cells in place (raw), and
			// the V loop copies it only when the kernel does not run the chunk
			kraw[ci] = false
			if fk_on && p.col_sum[ci] && !(p.col_avg.len > ci && p.col_avg[ci]) && p.exprs[j].is_field() {
				c := ch.col(p.exprs[j].field)
				if c.all_valid() && c.kind() == .decimal128 && c.scalar_type() == .decimal_type {
					kraw[ci] = true
					cv << FlVec{
						vk:    .dec
						scale: c.decimal_scale()
						col:   c
					}
					continue
				}
			}
			// piece 148: a summed-only column the lanes fold (the dirc test below) may take a
			// kept-row fold's values compact
			lc := p.col_sum[ci] && !(p.col_avg.len > ci && p.col_avg[ci]) && g.lane[ci] != 2
				&& !fl_sum_lanes_off
			cv << fl_vec_view_kept_ar(ch, p.exprs[j], kp, nk, lar, lc) or {
				g.bail = true
				return g
			}
		}
		// piece 148: the run reads compact values only when every lane it keeps is one (its sel is
		// then none: the t-th kept row's value is each lane's t-th); a chunk with another lane
		// writes the compact ones out at their rows, as piece 129 did
		kcs.clear()
		mut kfull := false
		for ci in 0 .. ncol {
			if cv[ci].kc {
				kcs << ci
			} else if cv[ci].vk == .float_ && p.col_sum[ci] && !(p.col_avg.len > ci && p.col_avg[ci])
				&& g.lane[ci] != 2 && !fl_sum_lanes_off && isnil(ks) {
				kfull = true
			}
		}
		if kcs.len > 0 && kfull {
			for ci in kcs {
				mut out := fl_arena_f64(lar, rows)
				po := unsafe { &f64(out.data) }
				pv := unsafe { &f64(cv[ci].flts.data) }
				for t in 0 .. nk {
					unsafe {
						po[kp[t]] = pv[t]
					}
				}
				cv[ci] = FlVec{
					vk:   .float_
					flts: out
				}
			}
			kcs.clear()
		}
		// a binding the rest neither reads nor sums still refuses as the walker's would (a lookup
		// never refuses: a missing value is the walker's absent, bound and unread)
		for j, e in p.exprs {
			if !e.is_field() && isnil(e.lk) && j !in p.col_expr {
				fl_vec(ch, e) or {
					g.bail = true
					return g
				}
			}
		}
		// the dictionary fast path: one text key column (a dictionary column's, or a text lookup's)
		one_dict := kv.len == 1 && kv[0].vk == .text && kv[0].dnode.len > 0
		// a one-bool key (cx-core-code#329): its two groups by the row's 0 / 1, as one_dict's codes
		one_bool := kv.len == 1 && kv[0].vk == .bool_
		mut dmap := []int{}
		if one_dict {
			dmap = []int{len: kv[0].dnode.len, init: -1}
		} else if one_bool {
			dmap = []int{len: 2, init: -1}
		}
		// the lookups (lever 6): the comparisons' operands, and the columns whose missing rows a
		// kept row may not read
		cn := fl_cmp_vecs_narrow(ch, p.cmps, kp, nk, scr) or {
			g.bail = true
			return g
		}
		cvs := cn.cvs
		// piece 152 (narrow_rows, fused_cmp_narrow.v): the rows the leading presence comparisons
		// kept, and the loop below from the first comparison after them (no compact kept values:
		// those are by the selection's kept rows' places)
		mut c0 := 0
		if cn.pre > 0 && kcs.len == 0 {
			// the rows go to `sel`, where every reader after the loop (the run's sel) takes kept
			// rows from — not the narrowing's own scratch (box-1-ce273j: 'array.slice: slice bounds
			// out of range' at the run's sel[..nk] when the selection kept every row)
			if sel.len < rows {
				sel = []int{len: rmax}
			}
			if cn.nk > 0 && voidptr(cn.kp) != voidptr(sel.data) {
				unsafe { vmemmove(sel.data, cn.kp, cn.nk * int(sizeof(int))) }
			}
			kp = unsafe { &int(sel.data) }
			nk = cn.nk
			c0 = cn.pre
			g_fl_narrow_rows++
		}
		// the rows an inner [join] matches nothing for (fused_list_join.v): dropped from the kept
		// rows below, before any comparison or missing value is judged on them
		mut drops := [][]bool{}
		for jn in p.joins {
			// read here alone: the worker's own arrays (cx-platform-store#93, fl_join_vec_scr)
			jv := fl_join_vec_scr(ch, jn.pres, scr) or {
				fl_vec(ch, jn.pres) or {
					g.bail = true
					return g
				}
			}
			if jv.miss.len > 0 {
				drops << jv.miss
			}
		}
		mut misses := [][]bool{}
		if p.lookups {
			for v in kv {
				if v.miss.len > 0 {
					misses << v.miss
				}
			}
			for v in cv {
				if v.miss.len > 0 {
					misses << v.miss
				}
			}
		}
		// the [where]s the selection kernels do not take (lever 6's comparisons of two operands) and
		// the lookups' missing rows narrow the kept rows here, before the key and sum kernels read
		// them (cx-core-code#258: the key kernel counted every row sf_keep_col kept, and the sum
		// kernel folded a row the V loop had dropped, under a stale kg entry). A comparison that
		// cannot decide, or a kept row that reads a missing value, bails the chunk as before.
		if cvs.len > 0 || misses.len > 0 || drops.len > 0 {
			if isnil(kp) {
				if sel.len < rows {
					sel = []int{len: rmax}
				}
				for t in 0 .. nk {
					sel[t] = t
				}
				kp = unsafe { &int(sel.data) }
			}
			mut w := 0
			for t in 0 .. nk {
				i := unsafe { kp[t] }
				mut kept := true
				for d in drops {
					if d[i] {
						kept = false
						break
					}
				}
				if !kept {
					continue
				}
				for k in c0 .. cvs.len {
					r := fl_cmp_keeps(unsafe { &cvs[k] }, i)
					if r < 0 {
						g.bail = true
						return g
					}
					if r == 0 {
						kept = false
						break
					}
				}
				if !kept {
					continue
				}
				for m in misses {
					if m[i] {
						g.bail = true
						return g
					}
				}
				for ci in kcs {
					unsafe {
						cv[ci].flts[w] = cv[ci].flts[t]
					}
				}
				unsafe {
					kp[w] = i
				}
				w++
			}
			nk = w
		}
		// the summed-only decimal columns the kernel folds, in a `cx build --native` executable and
		// its training run. Only decimals: $sum folds them on the exact lane, so a partial per chunk
		// is the same answer in any grouping; an int column's $sum is a checked i64 left fold whose
		// error depends on every row-order prefix, which a chunk's partial does not see.
		mut nd := 0
		for ci in 0 .. ncol {
			dirc[ci] = false
			if !p.col_sum[ci] || (p.col_avg.len > ci && p.col_avg[ci]) {
				continue
			}
			if !isnil(ks) && ks.dcols[ci] {
				// P3r: folded by pass 2 (lane 3: no lane kept, no run)
				dirc[ci] = true
				g.lane[ci] = 3
				nd++
			} else if cv[ci].vk == .float_ && g.lane[ci] != 2 && !fl_sum_lanes_off && isnil(ks) {
				dirc[ci] = true
				g.lane[ci] = 1
				nd++
			} else {
				if g.lane[ci] == 1 {
					g.lanes_to_cols(ci, ncol)
				}
				g.lane[ci] = 2
			}
		}
		kvp.clear()
		kvr.clear()
		if fk_on {
			for ci in 0 .. ncol {
				kin[ci] = p.col_sum[ci] && !(p.col_avg.len > ci && p.col_avg[ci]) && cv[ci].vk == .dec
				if kin[ci] {
					// a local, not `kvp << if …`: this V fork's C gen emits an if-expression pushed
					// into a []voidptr as a statement inside a compound literal (C syntax error).
					mut vp := voidptr(cv[ci].ints.data)
					if kraw[ci] {
						vp = cv[ci].col.values_ptr()
					}
					kvp << vp
					kvr << kraw[ci]
				}
			}
		}
		if (kvp.len > 0 || nd > 0 || nf > 0) && kg.len < nk {
			kg = []int{len: rmax}
		}
		kon := kvp.len > 0
		mut npush := 0
		for ci in 0 .. ncol {
			skip[ci] = (kon && kin[ci]) || dirc[ci] || gfc[ci]
			if !skip[ci] {
				npush++
			}
		}
		// the key kernel (fl-gkey): every key part a dictionary text column whose codes mix into at
		// most fl_gkey_span indices; it finds and counts each kept row's group, and V opens a group
		// for a code it has not mapped yet. A text lookup's key (fused_lookup.v: a dictionary of
		// nodes and each row's index in lids, no column) is not a dictionary column: the V loop keys
		// it (cx-core-code#257 — the kernel read the width of its nil column)
		mut gkf := voidptr(0)
		if fk_on && kv.len > 0
			&& kv.all(it.vk == .text && it.dnode.len > 0 && it.lids.len == 0 && !isnil(it.col)) {
			mut span := 1
			mut ws := []int{cap: kv.len}
			mut kip := []voidptr{cap: kv.len}
			mut kst := []int{cap: kv.len}
			for v in kv {
				w := v.col.width()
				if w !in [1, 2, 4] || span > fl_gkey_span / v.dnode.len {
					span = 0
					break
				}
				ws << w
				kip << v.col.values_ptr()
				kst << span
				span *= v.dnode.len
			}
			if span > 0 {
				gkf = fk_gkey_find(ws)
			}
			if !isnil(gkf) {
				if kg.len < nk {
					kg = []int{len: rmax}
				}
				mut pm := []int{len: span, init: -1}
				mut t := 0
				for {
					t = fk_gkey_run(gkf, t, nk, kp, kip, kst, pm, unsafe { &int(kg.data) }, unsafe { &int(g.counts.data) })
					if t >= nk {
						break
					}
					i := if isnil(kp) { t } else { unsafe { kp[t] } }
					// the code's group by the key's image, as the V loop finds it (opened at its
					// first appearance)
					img.clear()
					for v in kv {
						fl_image_into(&v, i, mut img)
					}
					view := unsafe { tos(img.data, img.len) }
					mut gi := g.index[view] or { -1 }
					if gi < 0 {
						gi = g.keys.len
						k := img.bytestr()
						g.keys << k
						g.index[k] = gi
						g.counts << 0
						g.first << row + i
						for _ in 0 .. ncol {
							g.cols << FlCol{}
						}
					}
					mut kc := 0
					for j, v in kv {
						kc += v.col.dict_index(i) * kst[j]
					}
					pm[kc] = gi
				}
				for t2 in 0 .. nk {
					if npush == 0 {
						break
					}
					i := if isnil(kp) { t2 } else { unsafe { kp[t2] } }
					gi := kg[t2]
					for ci in 0 .. ncol {
						if !skip[ci] {
							g.cols[gi * ncol + ci].push(unsafe { &cv[ci] }, i)
						}
					}
				}
			}
		}
		for t in 0 .. nk {
			if !isnil(gkf) {
				break
			}
			i := if isnil(kp) { t } else { unsafe { kp[t] } }
			mut gi := -1
			if one_dict {
				gi = dmap[kv[0].dict_id(i)]
			} else if one_bool {
				gi = dmap[int(kv[0].ints[i])]
			}
			if gi < 0 {
				img.clear()
				for v in kv {
					fl_image_into(&v, i, mut img)
				}
				view := unsafe { tos(img.data, img.len) }
				gi = g.index[view] or { -1 }
				if gi < 0 {
					gi = g.keys.len
					k := img.bytestr()
					g.keys << k
					g.index[k] = gi
					g.counts << 0
					g.first << row + i
					for _ in 0 .. ncol {
						g.cols << FlCol{}
					}
				}
				if one_dict {
					dmap[kv[0].dict_id(i)] = gi
				} else if one_bool {
					dmap[int(kv[0].ints[i])] = gi
				}
			}
			g.counts[gi]++
			if kon || nd > 0 || nf > 0 {
				kg[t] = gi
			}
			if npush > 0 {
				for ci in 0 .. ncol {
					if !skip[ci] {
						g.cols[gi * ncol + ci].push(unsafe { &cv[ci] }, i)
					}
				}
			}
		}
		// cx-platform-store#93: the folded columns, each kept row by its group (fused_group_fold.v)
		if nf > 0 && nk > 0 && !fl_gfold_chunk(mut g, ch, p, cv, kp, nk, kg, ncol) {
			g.fdecl = true
			return g
		}
		if !isnil(ks) {
			// P3r pass 1: the chunk's kept rows and their groups, off the heap
			if g.keys.len > fl_stream_keys_max {
				ks.over = true
				return g
			}
			x := chi - c_lo
			unsafe {
				ks.nk[x] = nk
				ks.so[x] = ks.at
				if !isnil(kp) && nk > 0 {
					ks.ls[x] = 1
					for t in 0 .. nk {
						ks.sel[ks.at + t] = u16(kp[t])
					}
				}
				for t in 0 .. nk {
					ks.gid[ks.at + t] = u8(kg[t])
				}
			}
			ks.at += nk
		} else if nd > 0 && nk > 0 {
			mut r := FlRun{
				nk:   nk
				gid:  fl_run_ints(kg, nk)
				vals: [][]f64{len: ncol}
			}
			if kcs.len > 0 {
				// piece 148: every lane of the run is its kept rows' values, by their place
				g_fl_kept_lane++
			} else if !isnil(kp) {
				r.sel = fl_run_ints(sel, nk)
			}
			for ci in 0 .. ncol {
				if dirc[ci] {
					r.vals[ci] = cv[ci].flts
				}
			}
			g.runs << r
		}
		if kon {
			ng := g.counts.len
			if khit.len < ng {
				khit << []u8{len: ng - khit.len}
				ktl << []int{len: ng - ktl.len}
			}
			if kacc.len < ng * kvp.len {
				kacc << []i64{len: ng * kvp.len - kacc.len}
			}
			ran, nt := fk_gsum_chunk(nk, kp, unsafe { &int(kg.data) }, kvp, kvr, unsafe { &i64(kacc.data) },
				unsafe { &u8(khit.data) }, unsafe { &int(ktl.data) })
			if ran {
				// each touched group's partial is one value of its column
				for x in 0 .. nt {
					gi := ktl[x]
					khit[gi] = 0
					mut j := 0
					for ci in 0 .. ncol {
						if !kin[ci] {
							continue
						}
						mut c := unsafe { &g.cols[gi * ncol + ci] }
						c.want(if cv[ci].vk == .dec { u8(4) } else { u8(1) }, cv[ci].scale)
						v := kacc[gi * kvp.len + j]
						if c.vk == 3 {
							c.nodes << if cv[ci].vk == .dec {
								fl_dec_node(v, cv[ci].scale)
							} else {
								cx.mk_int(v)
							}
						} else {
							c.ints << v
						}
						j++
					}
				}
			} else {
				// no kernel, or its bail: the V loop appends every kept row's value, a column left
				// in place copied first (fl_vec refuses a cell past the i64: the walker answers)
				for ci in 0 .. ncol {
					if kraw[ci] {
						cv[ci] = fl_vec(ch, p.exprs[p.col_expr[ci]]) or {
							g.bail = true
							return g
						}
					}
				}
				for t in 0 .. nk {
					i := if isnil(kp) { t } else { unsafe { kp[t] } }
					gi := kg[t]
					for ci in 0 .. ncol {
						if kin[ci] {
							g.cols[gi * ncol + ci].push(unsafe { &cv[ci] }, i)
						}
					}
				}
			}
		}
		row += rows
	}
	return g
}

// fl_groups_of answers the list's groups, scanned on fused_workers(…) workers and merged in chunk
// order; none when a chunk declines.
fn fl_groups_of(l &cx.ShapedRecordList, p &FlPlan, ncol int) ?FlGroups {
	return fl_groups_run(l, p, ncol, fl_stream_cols(l, p, ncol))
}

// fl_groups_run is fl_groups_of; `dk` (cx-core-code#273 P3r, fl_stream_cols): the summed-only
// float columns folded by the workers that scan them — pass 1 (fl_scan with a FlKeep a range)
// reads the keys and the [where]s, pass 2 and the stitch fold `dk` (fl_stream_finish). none of
// them: today's route, the lanes kept for the fold after the scan.
fn fl_groups_run(l &cx.ShapedRecordList, p &FlPlan, ncol int, dk []int) ?FlGroups {
	nch := l.chunks.len
	t := fused_workers(nch)
	mut parts := []FlPart{}
	mut keeps := []&FlKeep{}
	defer {
		fl_keeps_free(keeps)
	}
	mut hc0 := u64(0)
	mut hb0 := usize(0)
	if dk.len > 0 {
		hc0 = gc_cycles()
		hb0 = gc_heap_usage().bytes_since_gc
		mut dcols := []bool{len: ncol}
		for ci in dk {
			dcols[ci] = true
		}
		for k in 0 .. t {
			keeps << fl_keep_new(l, nch * k / t, nch * (k + 1) / t, dcols)
		}
	}
	if t == 1 {
		mut k0 := voidptr(0)
		if keeps.len > 0 {
			k0 = voidptr(keeps[0])
		}
		parts << fl_scan(l, p, ncol, 0, nch, 0, k0)
	} else {
		// piece 78 (pool): the kept workers (fused_pool.v)
		mut r0s := []int{len: t}
		mut row0 := 0
		mut lo := 0
		for k in 0 .. t {
			hi := nch * (k + 1) / t
			r0s[k] = row0
			for c in lo .. hi {
				row0 += l.chunks[c].rows
			}
			lo = hi
		}
		parts = []FlPart{len: t}
		lpp := unsafe { &FlPart(parts.data) }
		fw_run(t, fn [l, p, ncol, nch, t, r0s, lpp, keeps] (k int) {
			mut kp := voidptr(0)
			if keeps.len > 0 {
				kp = voidptr(keeps[k])
			}
			unsafe {
				lpp[k] = fl_scan(l, p, ncol, nch * k / t, nch * (k + 1) / t, r0s[k], kp)
			}
		})
	}
	// P3r: a range opened more than fl_stream_keys_max groups — today's route
	if keeps.any(it.over) {
		return fl_groups_run(l, p, ncol, []int{})
	}
	for pt in parts {
		if pt.bail {
			return none
		}
	}
	// cx-platform-store#93: a folded int column some range declined: the unfolded columns
	if parts.any(it.fdecl) {
		return fl_groups_refold(l, p, ncol)
	}
	mut g := FlGroups{}
	mut gmaps := [][]int{cap: parts.len}
	for pt in parts {
		mut gm := []int{len: pt.keys.len}
		for lg, k in pt.keys {
			// read in place: a new key's missed read built an error value (cx-core-code#225)
			gi_at := unsafe { &int(g.index.value_ptr(k)) }
			mut gi := if isnil(gi_at) { -1 } else { *gi_at }
			if gi < 0 {
				gi = g.nkeys
				g.nkeys++
				g.index[k] = gi
				g.counts << 0
				g.first << pt.first[lg]
			}
			g.counts[gi] += pt.counts[lg]
			gm[lg] = gi
		}
		gmaps << gm
	}
	g.cols = []FlCol{len: g.nkeys * ncol}
	// cx-platform-store#93: the folded int columns' accumulators merged in chunk order (a prefix
	// past the i64 declines to the unfolded columns), the fold's counters (fused_group_fold.v)
	if !fl_gfold_groups(parts, gmaps, p, ncol, mut g) {
		return fl_groups_refold(l, p, ncol)
	}
	if ncol == 0 || g.nkeys == 0 {
		return g
	}
	// cx-core-code#309: a summed-only float column every range left as lanes folds from them, one
	// worker a column; one that some range holds as runs goes back to runs in the others
	mut lcols := []int{}
	for ci in 0 .. ncol {
		mut any := false
		mut all := true
		for pt in parts {
			if pt.lane[ci] == 1 {
				any = true
			} else if pt.lane[ci] == 2 {
				all = false
			}
		}
		if any && all {
			lcols << ci
		} else if any {
			for mut pt in parts {
				if pt.lane[ci] == 1 {
					pt.lanes_to_cols(ci, ncol)
				}
			}
		}
	}
	// the columns, appended in chunk order and folded per group; the groups split over the workers
	out := unsafe { &g.cols[0] }
	rt := if t < g.nkeys { t } else { g.nkeys }
	// cx-core-code#273 piece P1a: the merge's ranges and the lanes' folds run on the kept workers
	// (fw_run_pass), where each was a thread of its own
	mut nm := if lcols.len + dk.len == ncol { 0 } else if rt <= 1 { 1 } else { rt }
	cs, ca, cf := p.col_sum, p.col_avg, p.col_first
	nkeys := g.nkeys
	nmr := nm
	merge := fn [parts, gmaps, ncol, cs, ca, cf, nkeys, nmr, out] (k int) {
		fl_merge_cols(parts, gmaps, ncol, cs, ca, cf, nkeys * k / nmr, nkeys * (k + 1) / nmr, out)
	}
	// cx-core-code#273 P3r: pass 2 and the stitch fold the columns pass 1 did not read; the merge's
	// ranges run in pass 2's pass, beside it (as their threads ran beside it; piece P1a r2)
	if dk.len > 0 {
		mut res := []f64{len: g.nkeys * dk.len}
		if t <= 1 {
			for k in 0 .. nm {
				merge(k)
			}
			nm = 0
		}
		ok := fl_stream_finish(l, p, parts, gmaps, keeps, dk, g.nkeys, mut res, merge, nm)
		nm = 0
		if !ok {
			fn_release(voidptr(merge))
			return fl_groups_run(l, p, ncol, []int{})
		}
		for gi in 0 .. g.nkeys {
			for k, ci in dk {
				unsafe {
					out[gi * ncol + ci] = FlCol{
						has_p:   true
						partial: cx.mk_float(res[gi * dk.len + k])
						nfold:   g.counts[gi]
					}
				}
			}
		}
		g_fl_lane_streams++
		g_fl_sum_lanes += u64(dk.len)
		g_fl_stream_heap = if gc_cycles() == hc0 {
			i64(gc_heap_usage().bytes_since_gc) - i64(hb0)
		} else {
			-1
		}
	}
	// cx-core-code#309 (TPC-H q01: five columns, one worker each over 6 M rows, 12 ms): the groups
	// split over the workers — each group's adds stay its own, in row order (fl_lane_split)
	smin := if g_fl_lane_split_min > 0 { g_fl_lane_split_min } else { i64(fl_lane_split_rows) }
	mut kept := i64(0)
	for c in g.counts {
		kept += c
	}
	if t > 1 && lcols.len > 0 && !fl_lane_split_off && kept >= smin {
		// the merge's ranges run beside the split's bucketing, in its pass (as their threads ran
		// beside the split): before it, q01 / q07 read 1.1 ms slower (cell box-p-p1aload)
		fl_lane_split(parts, gmaps, ncol, lcols, g.counts, out, t, merge, nm)
		fn_release(voidptr(merge))
		return g
	}
	counts := g.counts
	if t <= 1 {
		for k in 0 .. nm {
			merge(k)
		}
		for ci in lcols {
			fl_lane_fold(parts, gmaps, ncol, ci, counts, out)
		}
		fn_release(voidptr(merge))
		return g
	}
	fw_run_pass(nm + lcols.len, fn [merge, nm, lcols, parts, gmaps, ncol, counts, out] (k int) {
		if k < nm {
			merge(k)
		} else {
			fl_lane_fold(parts, gmaps, ncol, lcols[k - nm], counts, out)
		}
	})
	fn_release(voidptr(merge))
	return g
}

// fl_lane_stream_env_off (CX_FUSED_LANE_STREAM=0) and g_fl_lane_stream_off (a test's): the summed
// float columns keep their lanes for the fold after the scan, as before (a measurement reads both).
const fl_lane_stream_env_off = os.getenv('CX_FUSED_LANE_STREAM') == '0'

// fl_stream_keys_max — the most groups a range may open for the streamed fold (a range that opens
// more stops its pass 1, and the pass runs today's route)
const fl_stream_keys_max = 256

// FlKeep is one range's pass 1 for the streamed fold (cx-core-code#273 P3r), off the collector's
// heap (libc, freed when the pass ends): each chunk's kept rows (nk), whether they are listed (ls:
// else every row of the chunk), where its rows and groups start (so), the kept rows' indices in
// their chunk (sel, u16: a chunk holds at most cx.chunk_rows_max rows) and their groups in the
// range's own numbering (gid, < fl_stream_keys_max) — three bytes a kept row.
@[heap]
struct FlKeep {
mut:
	dcols []bool
	nk    &int = unsafe { nil }
	ls    &u8  = unsafe { nil }
	so    &int = unsafe { nil }
	sel   &u16 = unsafe { nil }
	gid   &u8  = unsafe { nil }
	at    int
	over  bool
}

fn fl_keep_new(l &cx.ShapedRecordList, c_lo int, c_hi int, dcols []bool) &FlKeep {
	mut rows := 0
	for c in c_lo .. c_hi {
		rows += l.chunks[c].rows
	}
	n := c_hi - c_lo + 1
	return &FlKeep{
		dcols: dcols
		nk:    unsafe { &int(C.calloc(usize(n), sizeof(int))) }
		ls:    unsafe { &u8(C.calloc(usize(n), 1)) }
		so:    unsafe { &int(C.calloc(usize(n), sizeof(int))) }
		sel:   unsafe { &u16(C.malloc(usize(rows + 1) * sizeof(u16))) }
		gid:   unsafe { &u8(C.malloc(usize(rows + 1))) }
	}
}

fn fl_keeps_free(ks []&FlKeep) {
	for k in ks {
		unsafe {
			C.free(k.nk)
			C.free(k.ls)
			C.free(k.so)
			C.free(k.sel)
			C.free(k.gid)
		}
	}
}

// fl_stream_kind answers the kind every chunk's vector of `e` is expected to take, read from the
// first chunk's columns: 1 ints, 2 floats, 0 not known (a lookup, a slice, a conditional, a decimal,
// a text) — a summed-only column of kind 0 keeps the pass on today's route.
fn fl_stream_kind(e FlExpr, ch &cx.Chunk) int {
	if !isnil(e.lk) || !isnil(e.slc) || !isnil(e.iff) {
		return 0
	}
	mut k := 0
	if e.lit {
		k = if e.lit_flt {
			2
		} else if e.lit_dec {
			0
		} else {
			1
		}
	} else if e.op != 0 {
		if e.op != `+` && e.op != `-` && e.op != `*` {
			return 0
		}
		k = 1
		for kid in e.kids {
			kk := fl_stream_kind(kid, ch)
			if kk == 0 {
				return 0
			}
			if kk == 2 {
				k = 2
			}
		}
	} else {
		c := ch.col(e.field)
		if c.kind() == .float64 && c.scalar_type() == .float_type {
			k = 2
		} else if c.kind() == .integer && c.scalar_type() == .int_type {
			k = 1
		} else {
			return 0
		}
	}
	if e.cast_flt {
		return if k == 0 { 0 } else { 2 }
	}
	if e.cast_int {
		return if k == 1 { 1 } else { 0 }
	}
	return k
}

// fl_stream_cols answers the summed-only float columns the pass folds as it scans them (P3r), or
// none: the switch is off, a summed-only column's kind is not known, or there is no float one.
fn fl_stream_cols(l &cx.ShapedRecordList, p &FlPlan, ncol int) []int {
	if fl_lane_stream_env_off || g_fl_lane_stream_off || fl_sum_lanes_off || ncol == 0
		|| l.chunks.len == 0 || l.chunks[0].rows == 0 {
		return []int{}
	}
	ch := l.chunks[0]
	mut dk := []int{}
	for ci in 0 .. ncol {
		if !p.col_sum[ci] || (p.col_avg.len > ci && p.col_avg[ci]) {
			continue
		}
		if (p.col_ifold.len > ci && p.col_ifold[ci])
			|| (p.col_key.len > ci && p.col_key[ci] >= 0)
			|| (p.col_first.len > ci && p.col_first[ci]) {
			continue
		}
		k := fl_stream_kind(p.exprs[p.col_expr[ci]], ch)
		if k == 0 {
			return []int{}
		}
		if k == 2 {
			dk << ci
		}
	}
	return dk
}

// FlStream is one range's pass 2. Per group of the range (its own numbering): the ordinal of its
// first value in the group (s), its values (n), those before its first block boundary (hn, the
// head), where its head starts in `heads` (hof; column k's at hof + k * hn), where its finished
// blocks start in `bs` (bof; block j's column k at (bof + j) * nd + k) and how many (nb), and the
// block open at the range's end (tr, lg * nd + k). took: the most lane f64s a chunk took.
struct FlStream {
mut:
	s      []int
	n      []int
	hn     []int
	hof    []int
	bof    []int
	nb     []int
	bs     []f64
	tr     []f64
	heads  &f64 = unsafe { nil }
	nheads int
	took   i64
	fail   bool
}

// fl_arena_rewind hands arena `ar`'s block out again from its start: the chunk before's lanes
// are folded (P3r's pass 2 keeps no lane past its chunk).
fn fl_arena_rewind(ar voidptr) {
	if isnil(ar) {
		return
	}
	mut a := unsafe { &FlArena(ar) }
	a.at = 0
}

// fl_stream_fold is pass 2 over one range [c_lo, c_hi) (cx-core-code#273 P3r): chunk by chunk the
// summed columns' vectors (one chunk's lanes, the arena's block handed out again each chunk) are
// added into each group's open block — RULING SUM-270 (a)'s blocks of sum_block_rows values of the
// group, each from 0.0 — at the ordinal pass 1's prefix gave the group's first value in the range.
// The values before the group's first block boundary (its head) are written compact for the stitch.
@[direct_array_access]
fn fl_stream_fold(l &cx.ShapedRecordList, p &FlPlan, c_lo int, c_hi int, ks &FlKeep, dk []int, s []int, n []int) FlStream {
	nd := dk.len
	ng := n.len
	mut st := FlStream{
		s:   s
		n:   n
		hn:  []int{len: ng}
		hof: []int{len: ng}
		bof: []int{len: ng}
		nb:  []int{len: ng}
		tr:  []f64{len: ng * nd}
	}
	mut ord := []int{len: ng}
	mut hend := []int{len: ng}
	mut nextb := []int{len: ng}
	mut fb := []int{len: ng}
	mut blk := []f64{len: ng * nd}
	mut nh := 0
	mut nbs := 0
	for lg in 0 .. ng {
		s0 := s[lg]
		f := (s0 + sum_block_rows - 1) / sum_block_rows * sum_block_rows
		end := s0 + n[lg]
		ord[lg] = s0
		fb[lg] = f
		nextb[lg] = f
		hend[lg] = if end < f { end } else { f }
		st.hn[lg] = hend[lg] - s0
		st.hof[lg] = nh
		nh += st.hn[lg] * nd
		st.bof[lg] = nbs
		if end > f {
			nbs += (end - 1) / sum_block_rows - f / sum_block_rows
		}
	}
	st.bs = []f64{len: nbs * nd}
	st.nheads = nh
	if nh > 0 {
		st.heads = unsafe { &f64(C.malloc(usize(nh) * sizeof(f64))) }
	}
	lar := fl_arena_of()
	mut pv := []voidptr{len: nd, init: unsafe { nil }}
	mut kc := []bool{len: nd}
	mut vecs := []FlVec{len: nd}
	mut kps := []int{}
	mut rmax := 0
	for chi in c_lo .. c_hi {
		if l.chunks[chi].rows > rmax {
			rmax = l.chunks[chi].rows
		}
	}
	for chi in c_lo .. c_hi {
		x := chi - c_lo
		nk := unsafe { ks.nk[x] }
		if nk == 0 {
			continue
		}
		ch := l.chunks[chi]
		rows := ch.rows
		fl_arena_chunk(lar, rows, rows)
		fl_arena_rewind(lar)
		off := unsafe { ks.so[x] }
		// the chunk's kept rows, from pass 1's u16s into the worker's one array
		mut kp := &int(unsafe { nil })
		if unsafe { ks.ls[x] } != 0 {
			if kps.len < nk {
				kps = []int{len: rmax}
			}
			for t in 0 .. nk {
				kps[t] = int(unsafe { ks.sel[off + t] })
			}
			kp = unsafe { &int(kps.data) }
		}
		mut took := i64(0)
		for k, ci in dk {
			v := fl_vec_view_kept_ar(ch, p.exprs[p.col_expr[ci]], kp, nk, lar, true) or {
				st.fail = true
				return st
			}
			if v.vk != .float_ || v.miss.len > 0 {
				st.fail = true
				return st
			}
			vecs[k] = v
			pv[k] = voidptr(v.flts.data)
			kc[k] = v.kc
			took += i64(v.flts.len)
		}
		if !isnil(lar) {
			a := unsafe { &FlArena(lar) }
			took = a.took
		}
		if took > st.took {
			st.took = took
		}
		gp := unsafe { ks.gid + off }
		for t in 0 .. nk {
			lg := int(unsafe { gp[t] })
			ri := if isnil(kp) { t } else { unsafe { kp[t] } }
			o := ord[lg]
			if o < hend[lg] {
				h := st.hn[lg]
				base := st.hof[lg] + (o - s[lg])
				for k in 0 .. nd {
					i := if kc[k] { t } else { ri }
					pk := unsafe { &f64(pv[k]) }
					unsafe {
						st.heads[base + k * h] = pk[i]
					}
				}
			} else {
				if o == nextb[lg] {
					if o > fb[lg] {
						j := st.bof[lg] + st.nb[lg]
						for k in 0 .. nd {
							st.bs[j * nd + k] = blk[lg * nd + k]
						}
						st.nb[lg]++
					}
					for k in 0 .. nd {
						blk[lg * nd + k] = 0.0
					}
					nextb[lg] = o + sum_block_rows
				}
				for k in 0 .. nd {
					i := if kc[k] { t } else { ri }
					pk := unsafe { &f64(pv[k]) }
					blk[lg * nd + k] += unsafe { pk[i] }
				}
			}
			ord[lg] = o + 1
		}
	}
	for i in 0 .. ng * nd {
		st.tr[i] = blk[i]
	}
	// the last chunk's vectors were read through pv until here
	_ = vecs.len
	return st
}

// FlSeg is one block of a group that crosses a range edge (P3r's stitch): it opens in range
// position `b` of the group's ranges (that range's block open at its end) and takes the heads of
// the group's next ranges through `e` (the next range with a boundary, whose head closes it; or
// the last range).
struct FlSeg {
	gi int
	b  int
	e  int
}

// fl_stream_finish runs pass 2 on the ranges pass 1 scanned and stitches its blocks: each group's
// summed float columns as RULING SUM-270 (a) adds them — its values in chunk and row order cut in
// blocks of sum_block_rows, each from 0.0, the block sums added in order from 0.0 — into res (group
// gi's k-th column at gi * nd + k). false: a chunk's vector is not a float lane (today's route).
// `merge`'s `nm` parts (fl_groups_run's merge ranges) run in pass 2's pass, beside it
// (cx-core-code#273 piece P1a r2).
fn fl_stream_finish(l &cx.ShapedRecordList, p &FlPlan, parts []FlPart, gmaps [][]int, keeps []&FlKeep, dk []int, nkeys int, mut res []f64, merge fn (int), nm int) bool {
	nd := dk.len
	nr := parts.len
	nch := l.chunks.len
	// the prefix over the ranges: each (range, group) the ordinal of its first value in the group
	mut run := []int{len: nkeys}
	mut ss := [][]int{len: nr}
	mut ns := [][]int{len: nr}
	for r in 0 .. nr {
		m := parts[r].keys.len
		mut s := []int{len: m}
		mut n := []int{len: m}
		for lg in 0 .. m {
			gi := gmaps[r][lg]
			s[lg] = run[gi]
			n[lg] = parts[r].counts[lg]
			run[gi] += n[lg]
		}
		ss[r] = s
		ns[r] = n
	}
	mut sts := []FlStream{len: nr}
	spp := unsafe { &FlStream(sts.data) }
	// the merge's range k runs on part k after its range's fold (nm <= nr: the pass keeps nr parts,
	// so the kept workers the load started are enough — no thread starts inside the statement)
	fw_run(nr, fn [l, p, keeps, dk, ss, ns, nch, nr, spp, merge, nm] (k int) {
		unsafe {
			lo, hi := nch * k / nr, nch * (k + 1) / nr
			spp[k] = fl_stream_fold(l, p, lo, hi, keeps[k], dk, ss[k], ns[k])
		}
		for m := k; m < nm; m += nr {
			merge(m)
		}
	})
	defer {
		for st in sts {
			if !isnil(st.heads) {
				unsafe { C.free(st.heads) }
			}
		}
	}
	if sts.any(it.fail) {
		return false
	}
	// each group's ranges in order (range, its group there), and the blocks that cross a range edge
	mut gr := [][]int{len: nkeys}
	mut gl := [][]int{len: nkeys}
	for r in 0 .. nr {
		for lg, gi in gmaps[r] {
			if ns[r][lg] > 0 {
				gr[gi] << r
				gl[gi] << lg
			}
		}
	}
	mut segs := []FlSeg{}
	for gi in 0 .. nkeys {
		mut b := -1
		for x, r in gr[gi] {
			lg := gl[gi][x]
			if sts[r].n[lg] > sts[r].hn[lg] {
				if b >= 0 {
					segs << FlSeg{
						gi: gi
						b:  b
						e:  x
					}
				}
				b = x
			}
		}
		if b >= 0 {
			segs << FlSeg{
				gi: gi
				b:  b
				e:  gr[gi].len - 1
			}
		}
	}
	// the stitch: one task a crossing block, on the workers — its open block continued over the
	// next ranges' heads; a range with no boundary for the group is all head (fewer than
	// sum_block_rows values), the only chain longer than one head
	ns_ := segs.len
	mut sv := []f64{len: ns_ * nd}
	mut sadd := []i64{len: ns_}
	mut scap := []i64{len: ns_}
	svp := unsafe { &f64(sv.data) }
	sap := unsafe { &i64(sadd.data) }
	scp := unsafe { &i64(scap.data) }
	tt := if nr < ns_ { nr } else { ns_ }
	if tt > 0 {
		fw_run(tt, fn [segs, sts, gr, gl, nd, ns_, tt, svp, sap, scp] (w int) {
			for q in ns_ * w / tt .. ns_ * (w + 1) / tt {
				sg := segs[q]
				rb := gr[sg.gi][sg.b]
				lb := gl[sg.gi][sg.b]
				mut adds := i64(0)
				// the ranges between with no boundary for the group (all of the last segment's)
				mut nob := i64(0)
				if sg.e > sg.b {
					re := gr[sg.gi][sg.e]
					le := gl[sg.gi][sg.e]
					nob = i64(sg.e - sg.b - 1)
					if sts[re].n[le] == sts[re].hn[le] {
						nob++
					}
				}
				for k in 0 .. nd {
					mut c := sts[rb].tr[lb * nd + k]
					for x in sg.b + 1 .. sg.e + 1 {
						rx := gr[sg.gi][x]
						lg := gl[sg.gi][x]
						h := sts[rx].hn[lg]
						base := sts[rx].hof[lg] + k * h
						hp := sts[rx].heads
						for i in 0 .. h {
							c += unsafe { hp[base + i] }
						}
						if k == 0 {
							adds += i64(h)
						}
					}
					unsafe {
						svp[q * nd + k] = c
					}
				}
				unsafe {
					sap[q] = adds
					scp[q] = i64(sum_block_rows) * (nob + 1)
				}
			}
		})
	}
	// each group's block sums added in order from 0.0: a range's finished blocks, then the block
	// open at its end (continued over the heads after it)
	mut q := 0
	for gi in 0 .. nkeys {
		for k in 0 .. nd {
			res[gi * nd + k] = 0.0
		}
		for q < ns_ && segs[q].gi == gi {
			sg := segs[q]
			rb := gr[gi][sg.b]
			lg := gl[gi][sg.b]
			for k in 0 .. nd {
				mut tot := res[gi * nd + k]
				for j in 0 .. sts[rb].nb[lg] {
					tot += sts[rb].bs[(sts[rb].bof[lg] + j) * nd + k]
				}
				tot += sv[q * nd + k]
				res[gi * nd + k] = tot
			}
			q++
		}
	}
	// the measures of the pass (tests)
	mut heads := i64(0)
	mut peak := i64(0)
	mut rmax := 0
	for st in sts {
		heads += i64(st.nheads) * 8
		peak += st.took * 8
	}
	for ch in l.chunks {
		if ch.rows > rmax {
			rmax = ch.rows
		}
	}
	mut kept := i64(0)
	for c in run {
		kept += c
	}
	mut chain := i64(0)
	mut cap_ := i64(sum_block_rows)
	for x in 0 .. ns_ {
		if sadd[x] > chain {
			chain = sadd[x]
			cap_ = scap[x]
		}
	}
	g_fl_stream_peak = peak + heads
	g_fl_stream_bound = i64(nr) * i64(rmax) * 8 * i64(nd) + heads
	g_fl_stream_total = kept * 8 * i64(nd)
	g_fl_stream_chain = chain
	g_fl_stream_chain_cap = cap_
	return true
}

// cx-core-code#273 P3r (fl_stream_finish): the float folds follow the scan. g_fl_lane_streams
// counts the grouped passes whose summed float columns were folded by the workers that scanned
// them (pass 2) and stitched; g_fl_lane_bucket_calls the fl_lane_buckets calls. Of the last
// streamed pass: g_fl_stream_peak the bytes of lanes and heads it held at once, g_fl_stream_bound
// t x one chunk's lanes + the heads, g_fl_stream_total every kept row's lane bytes, g_fl_stream_chain
// the longest run of dependent adds after the scan and g_fl_stream_chain_cap 65,536 x (the ranges
// a group has no boundary in + 1), g_fl_stream_heap the heap bytes the pass allocated (-1: a
// collection ran inside it). g_fl_lane_stream_off (a test's) / CX_FUSED_LANE_STREAM=0: today's
// route.
__global (
	g_fl_lane_streams      u64
	g_fl_lane_bucket_calls u64
	g_fl_lane_stream_off   bool
	g_fl_stream_peak       i64
	g_fl_stream_bound      i64
	g_fl_stream_total      i64
	g_fl_stream_chain      i64
	g_fl_stream_chain_cap  i64
	g_fl_stream_heap       i64
)

// fl_lane_split_rows — the kept rows from which the lane columns' folds split by group over the
// workers (fl_lane_split); below it one worker a column folds them (fl_lane_fold).
const fl_lane_split_rows = 262144

// fl_lane_split_off (CX_FUSED_LANE_SPLIT=0): one worker a column, as before (cx-core-code#309; a
// measurement reads both).
const fl_lane_split_off = os.getenv('CX_FUSED_LANE_SPLIT') == '0'

// FlRunB is one run's kept rows by bucket of groups, each bucket's in row order: bucket b's rows
// are [off[b], off[b + 1]) of `idx` (the row's index in the chunk's lane) and `gg` (its group,
// the merged numbering; none when every bucket is one group).
struct FlRunB {
mut:
	off []int
	idx []u32
	gg  []int
}

// fl_lane_buckets answers, for the runs of one range, their kept rows by bucket (bof: each merged
// group's bucket; nb buckets; `one`: every bucket is one group, no group kept a row).
fn fl_lane_buckets(pt &FlPart, gm []int, bof []int, nb int, one bool) []FlRunB {
	g_fl_lane_bucket_calls++
	mut res := []FlRunB{len: pt.runs.len}
	pg := unsafe { &int(gm.data) }
	pb := unsafe { &int(bof.data) }
	mut fill := []int{len: nb}
	fill_ptr := !(fl_lane_fill_env_off || g_fl_lane_fill_off)
	for ri, r in pt.runs {
		if fill_ptr {
			res[ri] = fl_lane_fill_rows(&r, pg, pb, nb, one)
			g_fl_lane_fills++
			continue
		}
		mut off := []int{len: nb + 1}
		pr := unsafe { &int(r.gid.data) }
		for t in 0 .. r.nk {
			unsafe {
				off[pb[pg[pr[t]]] + 1]++
			}
		}
		for b in 0 .. nb {
			off[b + 1] += off[b]
			fill[b] = off[b]
		}
		mut idx := []u32{len: r.nk}
		mut gg := []int{len: if one { 0 } else { r.nk }}
		px := unsafe { &u32(idx.data) }
		pgg := unsafe { &int(gg.data) }
		ps := unsafe { &int(r.sel.data) }
		sel := r.sel.len > 0
		for t in 0 .. r.nk {
			unsafe {
				gi := pg[pr[t]]
				b := pb[gi]
				at := fill[b]
				fill[b] = at + 1
				px[at] = if sel { u32(ps[t]) } else { u32(t) }
				if !one {
					pgg[at] = gi
				}
			}
		}
		res[ri] = FlRunB{
			off: off
			idx: idx
			gg:  gg
		}
	}
	return res
}

// g_fl_lane_fills counts the runs fl_lane_buckets filled through the arrays' memory
// (fl_lane_fill_rows; cx-core-code#309 piece 122, fused_lane_fill_test.v). fl_lane_fill_env_off
// (CX_FUSED_LANE_FILL=0) and g_fl_lane_fill_off (a test's): the indexed cursors, as before (a
// measurement reads both).
__global g_fl_lane_fills = u64(0)
__global g_fl_lane_fill_off = false

const fl_lane_fill_env_off = os.getenv('CX_FUSED_LANE_FILL') == '0'

// cx-core-code#273 piece 155 (unfilled_runs): a chunk's run copied its kept rows' groups (FlRun.gid)
// and places (FlRun.sel) with clone — a heap array zero-filled, then copied over — and
// fl_lane_fill_rows made each run's bucket rows (idx) and groups (gg) zero-filled although its
// cursors write every one (box-1 arm64 q01 x20, prof-ce273p: __bzero 179 under array_clone_to_depth
// < fl_scan and 69 under fl_lane_fill_rows of 3,507 self samples). Both now come from the heap
// unfilled (the same spans; piece 154's fresh blocks faulted their pages in and lost).
// g_fl_unfilled_runs counts the arrays so taken; fl_unfilled_runs_env_off
// (CX_FUSED_UNFILLED_RUNS=0) and g_fl_unfilled_runs_off (a test's): clones and zero-filled
// buckets, as before.
__global g_fl_unfilled_runs = u64(0)
__global g_fl_unfilled_runs_off = false

const fl_unfilled_runs_env_off = os.getenv('CX_FUSED_UNFILLED_RUNS') == '0'

// fl_unfilled answers n cells of the heap, not zero-filled: the caller writes every one.
@[inline]
fn fl_unfilled[T](n int) []T {
	mut a := []T{cap: n}
	unsafe {
		a.grow_len(n)
	}
	return a
}

// fl_run_ints answers a copy of src[..n] for a run (piece 155): unfilled heap cells written by one
// copy; a clone with the switch off.
fn fl_run_ints(src []int, n int) []int {
	if fl_unfilled_runs_env_off || g_fl_unfilled_runs_off {
		return src[..n].clone()
	}
	mut a := fl_unfilled[int](n)
	if n > 0 {
		unsafe { vmemcpy(a.data, src.data, n * int(sizeof(int))) }
	}
	g_fl_unfilled_runs++
	return a
}

// fl_lane_fill_rows is one run's buckets as fl_lane_buckets' indexed loop fills them — each kept
// row's count under its bucket, the offsets, then each row at its bucket's cursor in row order —
// with the counts, offsets and cursors read and written through the arrays' memory: no bounds
// check, array_get or array_set (a memmove of the element) a row (TPC-H q01: 6 M rows a column).
@[direct_array_access]
fn fl_lane_fill_rows(r &FlRun, pg &int, pb &int, nb int, one bool) FlRunB {
	mut off := []int{len: nb + 1}
	mut fill := []int{len: nb}
	po := unsafe { &int(off.data) }
	pf := unsafe { &int(fill.data) }
	pr := unsafe { &int(r.gid.data) }
	nk := r.nk
	unsafe {
		for t in 0 .. nk {
			po[pb[pg[pr[t]]] + 1]++
		}
		for b in 0 .. nb {
			po[b + 1] += po[b]
			pf[b] = po[b]
		}
	}
	// piece 155: every row's place and group is written below (the counts add up to nk)
	unf := !(fl_unfilled_runs_env_off || g_fl_unfilled_runs_off)
	mut idx := if unf { fl_unfilled[u32](nk) } else { []u32{len: nk} }
	mut gg := if one { []int{} } else if unf { fl_unfilled[int](nk) } else { []int{len: nk} }
	if unf {
		g_fl_unfilled_runs++
	}
	px := unsafe { &u32(idx.data) }
	pgg := unsafe { &int(gg.data) }
	ps := unsafe { &int(r.sel.data) }
	sel := r.sel.len > 0
	unsafe {
		if one {
			if sel {
				for t in 0 .. nk {
					b := pb[pg[pr[t]]]
					at := pf[b]
					pf[b] = at + 1
					px[at] = u32(ps[t])
				}
			} else {
				for t in 0 .. nk {
					b := pb[pg[pr[t]]]
					at := pf[b]
					pf[b] = at + 1
					px[at] = u32(t)
				}
			}
		} else {
			for t in 0 .. nk {
				gi := pg[pr[t]]
				b := pb[gi]
				at := pf[b]
				pf[b] = at + 1
				px[at] = if sel { u32(ps[t]) } else { u32(t) }
				pgg[at] = gi
			}
		}
	}
	return FlRunB{
		off: off
		idx: idx
		gg:  gg
	}
}

// fl_lane_split folds the summed-only float columns `lcols` of every range as fl_lane_fold does —
// each group's values added in chunk and row order to one f64 from 0.0, the walker's left fold —
// with the groups split into buckets and one task a (bucket, column): a group's adds are one
// task's, in the same order, so every sum is fl_lane_fold's bit for bit, and the tasks of one
// column run on different workers. At most `t` buckets, each a range of groups of about equal
// kept rows; a bucket of one group folds into a local.
// `merge`'s `nm` parts (fl_groups_of's merge ranges) run in the bucketing pass, beside it
// (cx-core-code#273 piece P1a).
fn fl_lane_split(parts []FlPart, gmaps [][]int, ncol int, lcols []int, counts []int, out &FlCol, t int, merge fn (int), nm int) {
	nkeys := counts.len
	mut total := i64(0)
	for c in counts {
		total += c
	}
	// the buckets: consecutive groups, closed when they hold their share of the rows
	mut nb := if nkeys < t { nkeys } else { t }
	mut bof := []int{len: nkeys}
	mut blo := []int{cap: nb + 1}
	mut brows := []i64{cap: nb}
	// (a group a bucket when the workers are as many)
	share := if nkeys <= t { i64(0) } else { total / nb + 1 }
	mut acc := i64(0)
	blo << 0
	for gi in 0 .. nkeys {
		if gi > 0 && acc >= share && blo.len < nb {
			brows << acc
			acc = 0
			blo << gi
		}
		bof[gi] = blo.len - 1
		acc += counts[gi]
	}
	brows << acc
	nb = blo.len
	blo << nkeys
	mut one := true
	for b in 0 .. nb {
		if blo[b + 1] - blo[b] != 1 {
			one = false
		}
	}
	// each range's runs by bucket, a worker a range
	// piece 78 (pool): the kept workers (fused_pool.v); each range writes its own slot
	mut rb := [][]FlRunB{len: parts.len}
	ptp := unsafe { &FlPart(parts.data) }
	np := parts.len
	fw_run(np + nm, fn [ptp, gmaps, bof, nb, one, mut rb, np, merge] (pi int) {
		if pi >= np {
			merge(pi - np)
			return
		}
		rb[pi] = fl_lane_buckets(unsafe { &ptp[pi] }, gmaps[pi], bof, nb, one)
	})
	// piece 123 (lane_cols): a group a bucket — one task a bucket folds every lane column in one
	// walk of its rows, the largest buckets first, each to the worker with the fewest rows so far
	if one && !(fl_lane_cols_env_off || g_fl_lane_cols_off) {
		cw := if nb < t { nb } else { t }
		mut corder := []int{len: nb, init: index}
		for i in 1 .. nb {
			x := corder[i]
			mut j := i
			for j > 0 && brows[corder[j - 1]] < brows[x] {
				corder[j] = corder[j - 1]
				j--
			}
			corder[j] = x
		}
		mut cwb := [][]int{len: cw}
		mut cwr := []i64{len: cw}
		for b in corder {
			mut best := 0
			for w in 1 .. cw {
				if cwr[w] < cwr[best] {
					best = w
				}
			}
			cwb[best] << b
			cwr[best] += brows[b]
		}
		fw_run(cw, fn [parts, rb, ncol, lcols, counts, blo, cwb, out] (w int) {
			fl_lane_cols_run(parts, rb, ncol, lcols, counts, blo, cwb[w], out)
		})
		g_fl_sum_lanes += u64(lcols.len)
		g_fl_lane_splits++
		g_fl_lane_cols++
		return
	}
	// the tasks, the largest first, each to the worker with the fewest rows so far
	ntask := nb * lcols.len
	nw := if ntask < t { ntask } else { t }
	mut order := []int{len: nb, init: index}
	for i in 1 .. nb {
		x := order[i]
		mut j := i
		for j > 0 && brows[order[j - 1]] < brows[x] {
			order[j] = order[j - 1]
			j--
		}
		order[j] = x
	}
	mut wtasks := [][]int{len: nw}
	mut wrows := []i64{len: nw}
	for b in order {
		for li in 0 .. lcols.len {
			mut best := 0
			for w in 1 .. nw {
				if wrows[w] < wrows[best] {
					best = w
				}
			}
			wtasks[best] << b * lcols.len + li
			wrows[best] += brows[b]
		}
	}
	fw_run(nw, fn [parts, rb, ncol, lcols, counts, blo, wtasks, out] (w int) {
		fl_lane_split_run(parts, rb, ncol, lcols, counts, blo, wtasks[w], out)
	})
	g_fl_sum_lanes += u64(lcols.len)
	g_fl_lane_splits++
}

// g_fl_lane_cols counts the lane splits whose one-group buckets folded every lane column in one
// walk a bucket (fl_lane_cols_run; cx-core-code#309 piece 123, fused_lane_cols_test.v).
// fl_lane_cols_env_off (CX_FUSED_LANE_COLS=0) and g_fl_lane_cols_off (a test's): a task a
// (bucket, column), as before (a measurement reads both).
__global g_fl_lane_cols = u64(0)
__global g_fl_lane_cols_off = false

const fl_lane_cols_env_off = os.getenv('CX_FUSED_LANE_COLS') == '0'

// fl_lane_cols_run folds one worker's buckets, each one group (fl_lane_split's `one`), every lane
// column of `lcols` in one walk of the bucket's rows: run by run in chunk order, row by row in
// row order, each column's value added to that column's sum — so each column's adds are
// fl_lane_split_run's chain for that (bucket, column), in the same order, from the same 0.0. Up
// to eight columns are summed in registers when the run holds every column's lane; else each
// column of the run that holds its lane, from the sums' memory.
// RULING SUM-270 (a) (sum_blocks.v): a column's values are added in fixed blocks of 65,536 of its
// items — `acc` the open block from 0.0, `tot` the finished blocks' sums in order, `cnt` the
// column's items so far — as FBlockSum adds them in fl_lane_split_run, so a walk is cut where a
// block ends.
@[direct_array_access]
fn fl_lane_cols_run(parts []FlPart, rb [][]FlRunB, ncol int, lcols []int, counts []int, blo []int, buckets []int, out &FlCol) {
	nc := lcols.len
	mut acc := []f64{len: nc}
	mut tot := []f64{len: nc}
	mut cnt := []int{len: nc}
	mut pvs := []&f64{len: nc, init: unsafe { nil }}
	pa := unsafe { &f64(acc.data) }
	for b in buckets {
		for j in 0 .. nc {
			acc[j] = 0.0
			tot[j] = 0.0
			cnt[j] = 0
		}
		for pi, pt in parts {
			for ri, r in pt.runs {
				x := unsafe { &rb[pi][ri] }
				lo := x.off[b]
				hi := x.off[b + 1]
				if hi <= lo {
					continue
				}
				px := unsafe { &u32(x.idx.data) }
				mut full := true
				for j in 0 .. nc {
					if r.vals[lcols[j]].len == 0 {
						pvs[j] = unsafe { nil }
						full = false
					} else {
						pvs[j] = unsafe { &f64(r.vals[lcols[j]].data) }
					}
				}
				mut same := full && nc <= 8
				for j in 1 .. nc {
					if cnt[j] != cnt[0] {
						same = false
					}
				}
				if same {
					// every column at the same item: one walk, cut where their block ends
					mut an := cnt[0]
					mut s := lo
					for s < hi {
						if an != 0 && an % sum_block_rows == 0 {
							for j in 0 .. nc {
								tot[j] += acc[j]
								acc[j] = 0.0
							}
						}
						left := sum_block_rows - an % sum_block_rows
						e := if hi - s > left { s + left } else { hi }
						fl_lane_cols_regs(pvs, pa, nc, px, s, e)
						an += e - s
						s = e
					}
					for j in 0 .. nc {
						cnt[j] = an
					}
					continue
				}
				for j in 0 .. nc {
					pv := pvs[j]
					if isnil(pv) {
						continue
					}
					mut a := acc[j]
					mut an := cnt[j]
					mut s := lo
					for s < hi {
						if an != 0 && an % sum_block_rows == 0 {
							tot[j] += a
							a = 0.0
						}
						left := sum_block_rows - an % sum_block_rows
						e := if hi - s > left { s + left } else { hi }
						for k in s .. e {
							unsafe {
								a += pv[px[k]]
							}
						}
						an += e - s
						s = e
					}
					acc[j] = a
					cnt[j] = an
				}
			}
		}
		glo := blo[b]
		for j in 0 .. nc {
			unsafe {
				out[glo * ncol + lcols[j]] = FlCol{
					has_p:   true
					partial: cx.mk_float(tot[j] + acc[j])
					nfold:   counts[glo]
				}
			}
		}
	}
}

// fl_lane_cols_regs adds rows px[lo .. hi) of up to eight lanes pvs[0 .. nc) to the sums pa[0 ..
// nc), each sum held in a register over the rows: a row's value of each column added in row
// order, column by column — each column's chain the one-column fold's.
@[direct_array_access]
fn fl_lane_cols_regs(pvs []&f64, pa &f64, nc int, px &u32, lo int, hi int) {
	unsafe {
		p0 := pvs[0]
		p1 := if nc > 1 { pvs[1] } else { p0 }
		p2 := if nc > 2 { pvs[2] } else { p0 }
		p3 := if nc > 3 { pvs[3] } else { p0 }
		p4 := if nc > 4 { pvs[4] } else { p0 }
		p5 := if nc > 5 { pvs[5] } else { p0 }
		p6 := if nc > 6 { pvs[6] } else { p0 }
		p7 := if nc > 7 { pvs[7] } else { p0 }
		mut a0 := pa[0]
		mut a1 := if nc > 1 { pa[1] } else { 0.0 }
		mut a2 := if nc > 2 { pa[2] } else { 0.0 }
		mut a3 := if nc > 3 { pa[3] } else { 0.0 }
		mut a4 := if nc > 4 { pa[4] } else { 0.0 }
		mut a5 := if nc > 5 { pa[5] } else { 0.0 }
		mut a6 := if nc > 6 { pa[6] } else { 0.0 }
		mut a7 := if nc > 7 { pa[7] } else { 0.0 }
		match nc {
			1 {
				for k in lo .. hi {
					a0 += p0[px[k]]
				}
			}
			2 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
				}
			}
			3 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
				}
			}
			4 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
					a3 += p3[i]
				}
			}
			5 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
					a3 += p3[i]
					a4 += p4[i]
				}
			}
			6 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
					a3 += p3[i]
					a4 += p4[i]
					a5 += p5[i]
				}
			}
			7 {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
					a3 += p3[i]
					a4 += p4[i]
					a5 += p5[i]
					a6 += p6[i]
				}
			}
			else {
				for k in lo .. hi {
					i := px[k]
					a0 += p0[i]
					a1 += p1[i]
					a2 += p2[i]
					a3 += p3[i]
					a4 += p4[i]
					a5 += p5[i]
					a6 += p6[i]
					a7 += p7[i]
				}
			}
		}
		pa[0] = a0
		if nc > 1 {
			pa[1] = a1
		}
		if nc > 2 {
			pa[2] = a2
		}
		if nc > 3 {
			pa[3] = a3
		}
		if nc > 4 {
			pa[4] = a4
		}
		if nc > 5 {
			pa[5] = a5
		}
		if nc > 6 {
			pa[6] = a6
		}
		if nc > 7 {
			pa[7] = a7
		}
	}
}

// fl_lane_split_run folds one worker's tasks (bucket * lcols.len + the column's place in lcols).
fn fl_lane_split_run(parts []FlPart, rb [][]FlRunB, ncol int, lcols []int, counts []int, blo []int, tasks []int, out &FlCol) {
	for task in tasks {
		b := task / lcols.len
		ci := lcols[task % lcols.len]
		glo := blo[b]
		ghi := blo[b + 1]
		if ghi - glo == 1 {
			// RULING SUM-270 (a): fixed blocks of 65,536 (sum_blocks.v)
			mut a := FBlockSum{}
			mut an := 0
			for pi, pt in parts {
				for ri, r in pt.runs {
					if r.vals[ci].len == 0 {
						continue
					}
					x := unsafe { &rb[pi][ri] }
					pv := unsafe { &f64(r.vals[ci].data) }
					px := unsafe { &u32(x.idx.data) }
					for k in x.off[b] .. x.off[b + 1] {
						unsafe {
							a.add(an, pv[px[k]])
						}
						an++
					}
				}
			}
			unsafe {
				out[glo * ncol + ci] = FlCol{
					has_p:   true
					partial: cx.mk_float(a.sum())
					nfold:   counts[glo]
				}
			}
			continue
		}
		mut acc := new_fblock_sums(ghi - glo)
		for pi, pt in parts {
			for ri, r in pt.runs {
				if r.vals[ci].len == 0 {
					continue
				}
				x := unsafe { &rb[pi][ri] }
				pv := unsafe { &f64(r.vals[ci].data) }
				px := unsafe { &u32(x.idx.data) }
				pgg := unsafe { &int(x.gg.data) }
				for k in x.off[b] .. x.off[b + 1] {
					unsafe {
						acc.add(pgg[k] - glo, pv[px[k]])
					}
				}
			}
		}
		for gi in glo .. ghi {
			unsafe {
				out[gi * ncol + ci] = FlCol{
					has_p:   true
					partial: cx.mk_float(acc.sum(gi - glo))
					nfold:   counts[gi]
				}
			}
		}
	}
}

// fl_merge_cols appends, for the groups [glo, ghi), every range's run of each read column in
// chunk order, folding a summed-only column at group_sum_chunk values as the one-core pass does.
fn fl_merge_cols(parts []FlPart, gmaps [][]int, ncol int, col_sum []bool, col_avg []bool, col_first []bool, glo int, ghi int, out &FlCol) {
	for pi, pt in parts {
		gm := gmaps[pi]
		for lg in 0 .. gm.len {
			gi := gm[lg]
			if gi < glo || gi >= ghi {
				continue
			}
			for ci in 0 .. ncol {
				mut dst := unsafe { &out[gi * ncol + ci] }
				// a first-only column keeps its group's first value (fused_group_fold.v)
				if col_first.len > ci && col_first[ci] && dst.len() > 0 {
					continue
				}
				dst.append_run(&pt.cols[lg * ncol + ci], col_sum[ci], col_avg.len > ci && col_avg[ci])
			}
		}
	}
}

// want makes the column ready for a value of kind k (1 int, 2 float, 3 node, 4 a decimal at
// `scale`): a value of another kind, or a decimal of another scale, turns the column into nodes.
@[inline]
fn (mut c FlCol) want(k u8, scale i32) {
	if c.vk == 0 {
		c.vk = k
		c.scale = scale
	} else if (c.vk != k || (k == 4 && c.scale != scale)) && c.vk != 3 {
		c.nodes = c.fl_run_nodes()
		c.ints = []i64{}
		c.flts = []f64{}
		c.vk = 3
	}
}

// append_run appends an unfolded run `src` value by value; a summed-only column folds at
// group_sum_chunk values (a fold that does not answer stops this column's folding: the walker's
// [$sum] over [partial, run…] is its sum over the values, folded or not).
fn (mut c FlCol) append_run(src &FlCol, sum bool, avg bool) {
	mut s := sum
	match src.vk {
		1 {
			for x in src.ints {
				c.want(1, 0)
				if c.vk == 1 {
					c.ints << x
				} else {
					c.nodes << cx.mk_int(x)
				}
				if s && c.len() >= group_sum_chunk && !c.fold(avg) {
					s = false
				}
			}
		}
		2 {
			for x in src.flts {
				c.want(2, 0)
				if c.vk == 2 {
					c.flts << x
				} else {
					c.nodes << cx.mk_float(x)
				}
				if s && c.len() >= group_sum_chunk && !c.fold(avg) {
					s = false
				}
			}
		}
		3 {
			for x in src.nodes {
				c.want(3, 0)
				c.nodes << x
				if s && c.len() >= group_sum_chunk && !c.fold(avg) {
					s = false
				}
			}
		}
		4 {
			for x in src.ints {
				c.want(4, src.scale)
				if c.vk == 4 {
					c.ints << x
				} else {
					c.nodes << fl_dec_node(x, src.scale)
				}
				if s && c.len() >= group_sum_chunk && !c.fold(avg) {
					s = false
				}
			}
		}
		else {}
	}
}
