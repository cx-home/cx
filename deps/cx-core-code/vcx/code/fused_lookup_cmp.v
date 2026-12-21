@[has_globals]
module code

import cx
import os

// fused_lookup_cmp.v — a [where] comparing a float-valued lookup with a float field or a number
// (cx-core-code#272: TPC-H q15's [= [$map:get $rev $s.s_suppkey] $top] and q17's
// [< $l.l_quantity [$map:get $small $l.l_partkey]] as the colbars kit writes them).
//
// One operand is [$map:get $M $r.K] of a map bound in the comprehension's env (cx-stdlib/map
// through its import alias) by an int field K with every cell valid, every entry of M an int key
// whose value is a float; the other is a float field of the records, a float literal, or a name
// the comprehension does not bind holding a number (sf_flt_bound's). M is read once into an
// open-addressing table of its int keys and float values when the [where] is planned. The rows the
// fields' own [where]s keep are read per row (sf_keep_ors, after them): a key M does not hold, an
// entry whose value reads absent, or a NaN on either side bails the chunk — the walker then runs the
// comprehension and answers (or refuses) as it does — so a kept row is the walker's comparison of
// two floats (sf_cmp_f64). Anything else answers none: another operand, a rebound name, a value of
// another kind, a compound or text key.

// cx-core-code#309 piece 98 (lkcmp_kept): g_sf_lkcmp_kept counts the comparisons that read the
// table a grouping kept beside its lazy map (fused_lkcmp_kept_test.v). sf_lkcmp_kept_env_off
// (CX_FUSED_LKCMP_KEPT=0) and g_sf_lkcmp_kept_off (a test's): the map's entries read into a table
// of the comparison's own, as before (a measurement reads both).
__global g_sf_lkcmp_kept = u64(0)
__global g_sf_lkcmp_kept_off = false

const sf_lkcmp_kept_env_off = os.getenv('CX_FUSED_LKCMP_KEPT') == '0'

@[heap]
struct SfLkCmp {
mut:
	// lk: the table a grouping's [?to-map] kept beside the map (fa_flt_to_map: every key of the
	// map, each with a float value) — read in place of ints / vals / used, which are then empty
	lk &FlLookup = unsafe { nil }
	kf    int // the key field
	ff    int = -1 // the other operand's float field, or -1 for `lit`
	lit   f64
	lhs   bool // the lookup is the comparison's first operand
	op    int
	mask  u64
	ints  []i64
	vals  []f64
	used  []u8 // 0 an empty slot, 1 a float value, 2 a value that reads absent
	// text (cx-core-code#272, q19's [= $b "Brand#12"] of a text lookup): every value a text,
	// compared with the quoted string `ls` in code point order (sf_cmp_text); `strs` the values
	text bool
	ls   string
	strs []string
}

// sf_lkcmp_of answers comparison `cmp` (an sf_elem of the selection's ops) as SfLkCmp, or none.
fn sf_lkcmp_of(cmp cx.ProgramLiteral, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?&SfLkCmp {
	if isnil(env) || cmp.items().len != 2 || fused_name_rebound(cmp.name(), env) {
		return none
	}
	mut li := -1
	for i in 0 .. 2 {
		if gc := sp_call(cmp.items()[i], [], 2) {
			if sp_is_map_get(gc.name, env) {
				if li >= 0 {
					return none
				}
				li = i
			}
		}
	}
	if li < 0 {
		return none
	}
	gc := sp_call(cmp.items()[li], [], 2)?
	mb := gc.args()[0]
	if mb !is cx.ProgramBinding {
		return none
	}
	b := mb as cx.ProgramBinding
	if b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return none
	}
	mv := env.bind_get(b.name)?
	if !mv.is_map_node() {
		return none
	}
	kf := fl_field_of(gc.args()[1], bind, keys)
	if kf < 0 || fj_key_kind(l, kf) != 1 {
		return none
	}
	mut p := &SfLkCmp{
		kf:  kf
		lhs: li == 0
		op:  sf_op(cmp.name())
	}
	other := cmp.items()[1 - li]
	ff := fl_field_of(other, bind, keys)
	if ff >= 0 {
		if (sf_col_kind(l, ff)?) != .flt {
			return none
		}
		p.ff = ff
	} else if other is cx.ProgramLiteral && (other as cx.ProgramLiteral).kind == .string_lit {
		p.text = true
		p.ls = (other as cx.ProgramLiteral).str_val()
	} else if other is cx.ProgramLiteral {
		p.lit = sf_flt_lit(other as cx.ProgramLiteral)?
	} else if other is cx.ProgramBinding {
		p.lit = sf_num_bound(other as cx.ProgramBinding, bind, env)?
	} else {
		return none
	}
	// cx-core-code#309: the table a fused pass kept of this map (fl_pre_peek) tells its values' kind
	// with no entry read: values that are not this comparison's kind (a float, or a text for a
	// text comparison) are the decline the first such entry gives below — before a lazy map's
	// entries are made and three arrays are sized to the map (TPC-H q21's [> [$map:get $supps K] 1]
	// over 1.5 million int values)
	if lk := fl_pre_peek(mv) {
		if isnil(lk.jk) && !lk.pres && isnil(lk.sp) && (lk.ints.len > 0 || lk.flts.len > 0
			|| lk.texts.len > 0) {
			if (p.text && !lk.text) || (!p.text && !lk.flt) {
				return none
			}
		}
	}
	// cx-core-code#309 piece 98 (lkcmp_kept): a table of every key of the map, each with a float
	// value (a grouping's [?to-map], fa_flt_to_map) is the comparison's table as it is — a lazy
	// map's entries and index were made here, and three arrays sized to the map filled from them
	// (q02's $least: sf_lkcmp_of 87 of the caller's 172 samples, cell box-1-cea43)
	if !p.text && !sf_lkcmp_kept_env_off && !g_sf_lkcmp_kept_off {
		if lk := fl_pre_peek(mv) {
			if lk.flt && lk.full && lk.nk == 1 && isnil(lk.jk) && !lk.pres && isnil(lk.sp)
				&& !lk.dflt && !lk.dec && !lk.text && lk.slot.len > 0 && lk.flts.len > 0
				&& (lk.dir || lk.keys.len == lk.slot.len) {
				p.lk = lk
				g_sf_lkcmp_kept++
				return p
			}
		}
	}
	entries := mv.map_node().entries()
	mut size := 16
	for size < 2 * entries.len {
		size *= 2
	}
	p.mask = u64(size - 1)
	p.ints = []i64{len: size}
	p.vals = []f64{len: size}
	p.used = []u8{len: size}
	if p.text {
		p.strs = []string{len: size}
	}
	for en in entries {
		if en.is_compound() || en.key_type != .int_type || !en.key_value.is_int() {
			return none
		}
		st := sp_state_of(en)?
		if st == 1 && (if p.text { !en.value.is_string() } else { !en.value.is_float() }) {
			return none
		}
		v := en.key_value.int_value()
		mut s := int(fm_hash(v) & p.mask)
		for p.used[s] != 0 && p.ints[s] != v {
			s = int((u64(s) + 1) & p.mask)
		}
		if p.used[s] == 0 {
			p.ints[s] = v
			p.used[s] = st
			if st == 1 {
				if p.text {
					p.strs[s] = en.value.string_value()
				} else {
					p.vals[s] = en.value.float_value()
				}
			}
		}
	}
	return p
}

// sf_num_bound answers the number name `b` holds in `env` as a float (sf_flt_bound's rule, no field).
fn sf_num_bound(b cx.ProgramBinding, bind string, env &MatchEnv) ?f64 {
	if isnil(env) || b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return none
	}
	v := env.bind_get(b.name)?
	if v.is_float() {
		x := v.float_value()
		if x != x {
			return none
		}
		return x
	}
	if v.is_int() {
		i := v.int_value()
		if i >= -(i64(1) << 53) && i <= (i64(1) << 53) {
			return f64(i)
		}
	}
	return none
}

// sf_lkcmp_row answers whether row `i` of chunk `ch` meets `p`: 1 kept, 0 dropped, 2 undecided (a
// miss, an absent value, a NaN — the chunk bails).
@[direct_array_access]
fn sf_lkcmp_row(p &SfLkCmp, ch &cx.Chunk, i int) int {
	v := ch.col(p.kf).int_value(i)
	if !isnil(p.lk) {
		// the grouping's kept table (piece 98): a key it does not hold is undecided, as a miss
		xi := sf_lk_find1(p.lk, v)
		if xi < 0 || xi >= p.lk.flts.len {
			return 2
		}
		x := p.lk.flts[xi]
		y := if p.ff >= 0 { ch.col(p.ff).float_value(i) } else { p.lit }
		if x != x || y != y {
			return 2
		}
		c := if p.lhs { sf_cmp_f64(x, y) } else { sf_cmp_f64(y, x) }
		return int(sf_holds(p.op, c))
	}
	mut s := int(fm_hash(v) & p.mask)
	for p.used[s] != 0 && p.ints[s] != v {
		s = int((u64(s) + 1) & p.mask)
	}
	if p.used[s] != 1 {
		return 2
	}
	if p.text {
		c := sf_cmp_text(p.strs[s], p.ls)
		return int(sf_holds(p.op, if p.lhs { c } else { -c }))
	}
	x := p.vals[s]
	y := if p.ff >= 0 { ch.col(p.ff).float_value(i) } else { p.lit }
	if x != x || y != y {
		return 2
	}
	c := if p.lhs { sf_cmp_f64(x, y) } else { sf_cmp_f64(y, x) }
	return int(sf_holds(p.op, c))
}

// sf_lk_find1 answers the value index of one-int key `k` in table `lk` (its own slots: no join
// keys), or -1 for a key it does not hold or whose value reads absent — fl_lookup_find's answer,
// with no array made for the key.
@[direct_array_access; inline]
fn sf_lk_find1(lk &FlLookup, k i64) int {
	if lk.dir {
		d := u64(k) - u64(lk.dmin)
		if lk.dbits.len > 0 {
			return fl_dbits_at(lk, d)
		}
		if d >= u64(lk.slot.len) {
			return -1
		}
		return lk.slot[int(d)] - 1
	}
	mut s := int(fm_hash(k) & lk.mask)
	for lk.slot[s] != 0 {
		if lk.keys[s] == k {
			return if lk.slot[s] < 0 { -1 } else { lk.slot[s] - 1 }
		}
		s = int((u64(s) + 1) & lk.mask)
	}
	return -1
}
