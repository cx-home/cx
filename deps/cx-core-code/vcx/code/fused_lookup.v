@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_lookup.v — a map read by a row's key, as a kernel column of the grouping pass
// (cx-core-code#163 lever 6: TPC-H q5, q10 …; cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [group-by [$map:get $nat [$map:get $supn $l.l_suppkey]]]         [= $c [$map:get $q4 $l.l_orderkey]]
//   [where [= [$map:get $supn $l.l_suppkey] [$map:get $ordn $l.l_orderkey]]]
//
// A [$map:get $M K] (cx-stdlib/map through its import alias, `get` not rebound) of a map value M
// bound outside the comprehension, whose entries' values are all ints, all texts or (cx-core-code#272) all floats, by K an int
// field with no null or absent cell, another such lookup of int values, or a binding of one, is a
// column of the chunk: M is read once, when the comprehension is planned, into FlLookup — an
// open-addressing table of its int keys, the first entry of a key deciding as every [$map:get]
// answers the first — and each chunk's rows read it by their key. The value it answers is the
// walker's: the entry's int, or its text (each distinct text one node, read in place as a
// dictionary column's). A key M does not hold, or an entry whose value reads absent (a declared
// entry, an absence), is the walker's absent: the column marks the row missing, and a row the
// [where]s keep that reads a missing value — as a group key, a column the rest reads, or an operand
// of a [where]'s comparison — leaves the walker the comprehension (fl_scan's bail).
//
// The lookup is a group key, a binding (its kernel :lookup in the plan record), or an operand of a
// [where]'s [= A B] / [not [= A B]] (FlCmp), whose other operand is a lookup, a field, a binding of
// those, or an int or text literal: ints by value, texts by their bytes (sf_cmp_text, the
// selection's text equality); operands of two kinds, or a float or decimal operand, leave the walker
// the comprehension. Anything else — a key that is an expression or a text field, an M of mixed
// value kinds, a value of another kind, a compound key, an M that is no map or that the
// comprehension rebinds — answers none at the plan and the walker runs the comprehension.

// FlLookup is map M read into a table: its int keys (`nk` ints a key, lever 15: a tuple of int
// keys, nk of them per slot in `keys`), each slot's value (`slot`: 0 an empty slot, v + 1 the value
// at index v, -1 a key whose value reads absent), the values as ints, as decimals at one `scale`
// (lever 15: their signed mantissas in `ints`) or as texts with each distinct text's node.
@[heap]
struct FlLookup {
mut:
	text  bool
	dec   bool
	// flt: float values (cx-core-code#272: TPC-H q9's ps_supplycost cast :float), in `flts`
	flt   bool
	flts  []f64
	scale i32
	nk    int = 1
	mask  u64
	keys  []i64
	slot  []int
	ints  []i64
	texts []string
	nodes []cx.Node
	// a joined record's field (fused_list_join.v, cx-core-code#251): the keys are a join key
	// column's hash to its rows, `ints` the field's values by row, `tids` its texts' indices by row;
	// `pres` a join's presence (the row is all it answers)
	jk   &FlJoinKeys = unsafe { nil }
	tids []int
	pres bool
	// dflt: an int lookup under [?else LOOKUP D] (cx-core-code#272: q13's [?else [$map:get $per
	// $c.c_custkey] 0]): a key the map does not hold, or an entry whose value reads absent, answers
	// the int literal `dv` — eval_else's DEFAULT for an absence — instead of the missing mark
	dflt bool
	dv   i64
	// sp: a presence-only table (`pres`, no `jk`; fa_pres_to_map) is the probe a [where [$present
	// [$map:get M K]]] reads (sp_probe_of); no kernel reads its keys or values
	sp &SfProbe = unsafe { nil }
	// dir: a table indexed by the key itself (fa_int_to_map, cx-core-code#309): one int key, `slot`
	// one cell a key value in [dmin, dmin + slot.len) — the key's value index + 1, 0 for a value no
	// key has — and no `keys`; fl_lookup_find and fl_lookup_lane read it with no hash
	dir  bool
	dmin i64
	// dbits: a table by key value (`dir`) of ascending distinct keys as one bit a key value in
	// [dmin, dmin + dspan) and, a word of 64 values, the rank of the word's first key in `drank` —
	// a key's value index is its rank among the keys (cx-core-code#309 piece 97, fa_dir_bits_of;
	// fl_dbits_at reads it). `slot` then holds one unread cell (a table is kept: slot.len > 0)
	dbits []u64
	drank []u32
	dspan u64
	// drix: a text value map's bit table (piece 130, fm_lookup_par's map_dir_bits): each rank's value
	// index — the key's merged text index — where a key's rank is not its value index (empty: it is)
	drix []u32
	// full: the table holds every key of its map, each with a value (a grouping's [?to-map]:
	// fa_int_to_map, fa_flt_to_map) — a key it does not hold is the map's absence (fl_pre_get)
	full bool
	// trow: a text value map's rows (cx-core-code#309 piece 87, fused_map.v's text_rows): each key's
	// list row placed (FmRec's slots), the value field `tvf` read from the row's cell; no `slot`,
	// `texts` or `nodes` until fl_pre_find makes them (fl_text_rows_fill) for a kernel's read
	trow &FmRec = unsafe { nil }
	tvf  int
	// t0: a tuple table's first parts as one bit a value in [t0lo, t0lo + t0span) (cx-core-code#273
	// piece 150, fl_tuple_bits0_of): made once, by the first worker whose probe asks (t0st its
	// ticket), and read once t0ok is 1; no bits (t0bits empty) for a span past
	// fl_tuple_bits0_span_max. fl_lookup_tuple_lane answers a row whose first part has no bit
	// absent with no hash and no probe.
	t0st   u64
	t0ok   u64
	t0bits []u64
	t0lo   i64
	t0span u64
}

// fl_lookup_of answers `e` as a lookup column of the records `bind` walks: [$map:get $M K] with K an
// int field, an int-valued lookup, or a binding (`names`, `exprs`) of either.
fn fl_lookup_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlExpr {
	if isnil(env) {
		return none
	}
	if e is cx.ProgramDirective {
		return fl_else_lookup_of(e, bind, keys, l, names, exprs, env)
	}
	gc, field := fl_get_call(e)?
	if !sp_is_map_get(gc.name, env) {
		return none
	}
	mb := gc.args()[0]
	if mb !is cx.ProgramBinding {
		return none
	}
	b := mb as cx.ProgramBinding
	if b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() || b.name in names {
		return none
	}
	mv := env.bind_get(b.name) or { return none }
	if !mv.is_map_node() {
		return none
	}
	// the key: one int kernel, or (lever 15) a tuple ( K1, K2, … ) of them — the walker's compound
	// key of int members, a sequence (CKEY-1)
	mut kids := []FlExpr{}
	ka := gc.args()[1]
	if ka is cx.ProgramLiteral && (ka as cx.ProgramLiteral).kind == .sequence_lit {
		items := (ka as cx.ProgramLiteral).items()
		if items.len < 2 {
			return none
		}
		for it in items {
			kids << fl_lookup_key_of(it, bind, keys, l, names, exprs, env)?
		}
	} else {
		kids << fl_lookup_key_of(ka, bind, keys, l, names, exprs, env)?
	}
	lk := fl_lookup_table(mv, kids.len, field)?
	return FlExpr{
		lk:   lk
		kids: kids
	}
}

// fl_lookup_key_of answers a lookup's key as a kernel of int values: an int field with no null or
// absent cell, an int-valued lookup, or a binding of one of those.
fn fl_lookup_key_of(k cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlExpr {
	f := fl_field_of(k, bind, keys)
	if f >= 0 {
		if fj_key_kind(l, f) != 1 {
			return none
		}
		return FlExpr{
			field: f
		}
	}
	if k is cx.ProgramBinding {
		b := k as cx.ProgramBinding
		// a binding, or a joined record's field (fl_bound_index)
		j := fl_bound_index(b, names)
		if j < 0 {
			return none
		}
		x := exprs[j]
		if !isnil(x.lk) && !x.lk.text && !x.lk.dec && !x.lk.flt {
			return x
		}
		if x.is_field() && fj_key_kind(l, x.field) == 1 {
			return x
		}
		return none
	}
	x := fl_lookup_of(k, bind, keys, l, names, exprs, env)?
	if x.lk.text || x.lk.dec || x.lk.flt {
		return none
	}
	return x
}

// fl_int_tuple_image reads a compound key's canonical image when it is a sequence of exactly
// parts.len ints — `(` int (`, ` int)* `)`, each int an optional `-` and at most 18 digits with no
// leading zero — into parts; false for any other image, which compound_key_node then reads (the
// parser answers such an image as that sequence of int scalars, so the two readings agree).
fn fl_int_tuple_image(img string, mut parts []i64) bool {
	n := img.len
	if n < 3 || img[0] != `(` || img[n - 1] != `)` {
		return false
	}
	mut i := 1
	mut q := 0
	for {
		if q >= parts.len {
			return false
		}
		mut neg := false
		if i < n && img[i] == `-` {
			neg = true
			i++
		}
		st := i
		mut v := i64(0)
		for i < n && img[i] >= `0` && img[i] <= `9` {
			v = v * 10 + i64(img[i] - `0`)
			i++
		}
		d := i - st
		if d == 0 || d > 18 || (d > 1 && img[st] == `0`) {
			return false
		}
		parts[q] = if neg { -v } else { v }
		q++
		if i == n - 1 {
			break
		}
		if i + 1 >= n - 1 || img[i] != `,` || img[i + 1] != ` ` {
			return false
		}
		i += 2
	}
	return q == parts.len
}

// g_fl_rec_novalue counts the record lookups refused before the entries were made
// (fused_rec_novalue_test.v); fl_rec_novalue_env_off (CX_FUSED_REC_NOVALUE=0) and
// g_fl_rec_novalue_off (a test's): the entries read, as before (cx-core-code#309 piece 135; q16's
// [= $p [$map:get $parts $x.ps_partkey]] made 30,000 record nodes: 59 of its 283 caller samples).
__global g_fl_rec_novalue = u64(0)
__global g_fl_rec_novalue_off = false

const fl_rec_novalue_env_off = os.getenv('CX_FUSED_REC_NOVALUE') == '0'

// fl_lookup_table reads map `mv` into a FlLookup of `nk` int keys a key: one (its int keys — a string
// key never answers an int argument: the probe's kind-strict identity) or (lever 15) a tuple of nk
// (its compound keys that are sequences of nk ints, CKEY-1: a compound key of another shape never
// answers such a probe), the first entry of a key deciding; none for an int key not stored as an
// int, a lazy value, a value neither an int, a decimal nor a text, values of two kinds or decimals
// of two scales, or no value at all.
// fl_tcache — the slots of fl_lookup_table's text cache (by a string's address)
const fl_tcache = 256

fn fl_lookup_table(mv cx.Node, nk int, field string) ?&FlLookup {
	// the table the fused map pass made of this map from its columns (fm_lookup_of)
	// (one key, fm_lookup_of; a tuple of nk ints, fm_tuple_lookup_of)
	if field == '' {
		if lk := fl_pre_find(mv) {
			// a presence-only table (fa_pres_to_map) answers only a [$present] probe (sp_probe_of)
			if lk.nk == nk && (!lk.pres || !isnil(lk.jk)) {
				return lk
			}
		}
	}
	// cx-core-code#309 piece 135: a whole record of a record map the fused map pass built is no
	// value a table holds — none before the map's entries are made (each record a node), as after
	if field == '' && !fl_rec_novalue_env_off && !g_fl_rec_novalue_off {
		if _ := fl_pre_rec_find(mv) {
			g_fl_rec_novalue++
			return none
		}
	}
	// a record map the fused map pass built (cx-core-code#163, q16's $parts): a field's table made
	// from the list's columns, the key slots shared by the map's field tables
	if nk == 1 && field != '' {
		if z := fl_pre_rec_find(mv) {
			mut zm := unsafe { z }
			if lk := fm_rec_table(mut zm, field) {
				return lk
			}
		}
	}
	entries := mv.map_node().entries()
	mut size := 16
	for size < 2 * entries.len {
		size *= 2
	}
	mut p := &FlLookup{
		nk:   nk
		mask: u64(size - 1)
		keys: []i64{len: size * nk}
		slot: []int{len: size}
	}
	mut kind := 0 // 1 ints, 2 texts, 3 decimals, 4 floats
	mut tix := map[string]int{}
	mut tc_ptr := []u64{len: fl_tcache}
	mut tc_len := []int{len: fl_tcache}
	mut tc_ti := []int{len: fl_tcache, init: -1}
	mut parts := []i64{len: nk}
	for en in entries {
		if nk == 1 {
			if en.is_compound() {
				return none
			}
			if en.key_type != .int_type {
				continue
			}
			if !en.key_value.is_int() {
				return none
			}
			parts[0] = en.key_value.int_value()
		} else {
			if !en.is_compound() {
				continue // a scalar key never answers a tuple probe
			}
			if fl_int_tuple_image(en.key_value.string_value(), mut parts) {
				g_fl_ckey_scans++
			} else {
				kn := cx.compound_key_node(en.key_value.string_value())
				if !kn.is_sequence_node() {
					continue // an array key: kind-strict, never a sequence probe's
				}
				its := kn.sequence_node().items
				if its.len != nk {
					continue
				}
				mut ok := true
				for q, it in its {
					if !it.is_scalar_node() || it.scalar_kind() != .int_type
						|| it.scalar_value().kind() != .int_kind {
						ok = false
						break
					}
					parts[q] = it.scalar_value().int_value()
				}
				if !ok {
					return none // a member of another kind: its normalized identity is the walker's
				}
			}
		}
		mut s := int(fl_lookup_hash(parts) & p.mask)
		for p.slot[s] != 0 && !fl_lookup_key_is(p, s, parts) {
			s = int((u64(s) + 1) & p.mask)
		}
		if p.slot[s] != 0 {
			continue // the first entry of a key answers
		}
		for q in 0 .. nk {
			p.keys[s * nk + q] = parts[q]
		}
		st := sp_state_of(en)?
		if st == 2 {
			p.slot[s] = -1
			continue
		}
		mut x := en.value
		if field != '' {
			// cx-core-code#272 (q02 / q16): the field of a record value (map_member_step's literal
			// `.name`: the key's image); a value that is no record, a member it does not hold or a
			// declaration-only one is the walker's refusal, never a kernel's
			x = fl_record_field(x, field)?
		}
		if !x.is_scalar_node() {
			return none
		}
		sk := x.scalar_kind()
		if sk == .int_type && x.scalar_value().kind() == .int_kind {
			if kind != 0 && kind != 1 {
				return none
			}
			kind = 1
			p.ints << x.scalar_value().int_value()
			p.slot[s] = p.ints.len
		} else if sk == .decimal_type {
			// lever 15: decimals of one scale, held as their signed mantissas
			d := x.scalar_value().dec_fix() or { return none }
			if d.mant > u64(max_i64) || d.scale > 18 || (kind == 3 && d.scale != p.scale)
				|| (kind != 0 && kind != 3) {
				return none
			}
			kind = 3
			p.scale = d.scale
			p.ints << if d.neg { -i64(d.mant) } else { i64(d.mant) }
			p.slot[s] = p.ints.len
		} else if sk == .float_type && x.scalar_value().kind() == .float_kind {
			// cx-core-code#272: floats, each as the entry holds it (-0.0 and NaN carried)
			if kind != 0 && kind != 4 {
				return none
			}
			kind = 4
			p.flts << x.scalar_value().float_value()
			p.slot[s] = p.flts.len
		} else if sk == .string_type && x.scalar_value().kind() == .string_kind {
			if kind != 0 && kind != 2 {
				return none
			}
			kind = 2
			t := x.scalar_value().string_value()
			// a map built from a column holds one string per distinct text (its dictionary's
			// entry, a slice's or a lookup's node): the same bytes at the same address are the
			// same text, found here before the text's own hash (TPC-H q12's priorities, q09's
			// years and nations: one probe of tix per distinct text, not per entry)
			h := int((u64(voidptr(t.str)) >> 3) & u64(fl_tcache - 1))
			mut ti := -1
			if tc_ti[h] >= 0 && tc_ptr[h] == u64(voidptr(t.str)) && tc_len[h] == t.len {
				ti = tc_ti[h]
			} else {
				ti = tix[t] or { -1 }
				if ti < 0 {
					ti = p.texts.len
					tix[t] = ti
					p.texts << t
					p.nodes << x
				}
				tc_ptr[h] = u64(voidptr(t.str))
				tc_len[h] = t.len
				tc_ti[h] = ti
			}
			p.slot[s] = ti + 1
		} else {
			return none
		}
	}
	if kind == 0 {
		return none
	}
	p.text = kind == 2
	p.dec = kind == 3
	p.flt = kind == 4
	return p
}

// fl_get_call answers `e` as a plain call of two arguments, and the member a step on its result
// reads — [$map:get $M K].F, the record field the walker's step reads (code.md §6.2: stepping a
// call's result is binding it and stepping the binding) — or '' for none; none for any other path.
fn fl_get_call(e cx.ProgramNode) ?(cx.ProgramCall, string) {
	if e !is cx.ProgramCall {
		return none
	}
	c0 := e as cx.ProgramCall
	if c0.path().len == 0 {
		return sp_call(e, [], 2)?, ''
	}
	if c0.path().len != 1 {
		return none
	}
	st := c0.path()[0]
	if st.kind != .member || st.name == '' || st.computed_name != '' || st.name_kind != ''
		|| st.kind_test != .none || st.predicates.len > 0 {
		return none
	}
	bare := cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
		...c0.fields()
		path: []cx.ProgramPathStep{}
	}))
	return sp_call(bare, [], 2)?, st.name
}

// fl_record_field answers member `field` of record `x` as map_member_step reads it, or none.
fn fl_record_field(x cx.Node, field string) ?cx.Node {
	if !x.is_map_node() {
		return none
	}
	if x.map_is_shaped() {
		// a shaped record's keys are plain — no declaration, no duplicate — so its shape position
		// answers the first entry with the image, as the scan below does, without an entry view
		g_fl_shaped_fields++
		return x.map_get(field)
	}
	for me in x.map_node().entries() {
		if me.key_image_is(field) {
			if me.decl_kind() != '' {
				return none
			}
			return me.value
		}
	}
	return none
}

// fl_lookup_hash mixes a key's int parts.
@[inline]
fn fl_lookup_hash(parts []i64) u64 {
	mut h := fm_hash(parts[0])
	for q in 1 .. parts.len {
		h = fm_hash(i64(h ^ (u64(parts[q]) * 0x9e3779b97f4a7c15)))
	}
	return h
}

// fl_lookup_key_is reports whether slot `s` of `p` holds key `parts`.
@[direct_array_access; inline]
fn fl_lookup_key_is(p &FlLookup, s int, parts []i64) bool {
	for q in 0 .. p.nk {
		if p.keys[s * p.nk + q] != parts[q] {
			return false
		}
	}
	return true
}

// fl_dbits_at answers the value index of the key `d` above dmin in a bit table (FlLookup.dbits),
// or -1 for a key value with no key: the key's bit, then the rank of its word's first key and the
// bits below it in the word.
@[direct_array_access; inline]
fn fl_dbits_at(p &FlLookup, d u64) int {
	if d >= p.dspan {
		return -1
	}
	x := int(d >> 6)
	w := p.dbits[x]
	b := d & 63
	if (w >> b) & 1 == 0 {
		return -1
	}
	r := int(p.drank[x]) + C.__builtin_popcountll(w & ((u64(1) << b) - 1))
	return if p.drix.len > 0 { int(p.drix[r]) } else { r }
}

// fl_lookup_find answers the value index of key `parts` in `p`, or -1 for a key it does not hold
// or whose value reads absent.
@[direct_array_access; inline]
fn fl_lookup_find(p &FlLookup, parts []i64) int {
	if !isnil(p.jk) {
		// a joined record's field (cx-core-code#251): one int key, the join key column's hash
		r := fl_jk_find(p.jk, parts[0])
		if r < 0 || p.pres || !p.text {
			return r
		}
		return p.tids[r]
	}
	if p.dir {
		// the key's own cell: a key below dmin wraps past every cell (unsigned)
		d := u64(parts[0]) - u64(p.dmin)
		if p.dbits.len > 0 {
			return fl_dbits_at(p, d)
		}
		if d >= u64(p.slot.len) {
			return -1
		}
		return p.slot[int(d)] - 1
	}
	mut s := int(fl_lookup_hash(parts) & p.mask)
	for p.slot[s] != 0 {
		if fl_lookup_key_is(p, s, parts) {
			return if p.slot[s] < 0 { -1 } else { p.slot[s] - 1 }
		}
		s = int((u64(s) + 1) & p.mask)
	}
	return -1
}

// fl_lookup_lanes_off (CX_FUSED_LOOKUP_LANES=0): a lookup column probes a row at a time through
// fl_lookup_find (cx-core-code#309's lane probe off; a measurement reads both)
const fl_lookup_lanes_off = os.getenv('CX_FUSED_LOOKUP_LANES') == '0'

// fl_lookup_lane_rows — the rows fl_lookup_lane reads the home slots of before it resolves them
const fl_lookup_lane_rows = 256

// fl_lookup_lane answers, for each of the `rows` int keys at `pk`, the value index fl_lookup_find
// answers for it in `lk` (a table of one-int keys in its own slots: no join keys), or -1 for a key
// the table does not hold or whose value reads absent, into `pid`; and how many rows answered -1.
// A block of rows at a time: first each row's home slot — its slot and key cells read with no
// branch between rows, so the misses of a table past the cache overlap — then each row resolved
// from them, walking on only past a home slot another key holds.
@[direct_array_access]
fn fl_lookup_lane(lk &FlLookup, pk &i64, rows int, pid &int) int {
	ps := unsafe { &int(lk.slot.data) }
	pkeys := unsafe { &i64(lk.keys.data) }
	mask := lk.mask
	mut hs := [fl_lookup_lane_rows]int{}
	mut sv := [fl_lookup_lane_rows]int{}
	mut kv := [fl_lookup_lane_rows]i64{}
	mut nm := 0
	if lk.dir && lk.dbits.len > 0 {
		// a bit a key value (piece 97): the key's bit and the bits below it in its word
		dn := lk.dspan
		dmin := u64(lk.dmin)
		pb := unsafe { &u64(lk.dbits.data) }
		pr := unsafe { &u32(lk.drank.data) }
		// piece 130: a text map's rank to its value index
		pix := unsafe { &u32(lk.drix.data) }
		six := lk.drix.len > 0
		unsafe {
			for j in 0 .. rows {
				d := u64(pk[j]) - dmin
				mut x := -1
				if d < dn {
					w := pb[d >> 6]
					b := d & 63
					if (w >> b) & 1 != 0 {
						x = int(pr[d >> 6]) + C.__builtin_popcountll(w & ((u64(1) << b) - 1))
						if six {
							x = int(pix[x])
						}
					}
				}
				if x < 0 {
					nm++
				}
				pid[j] = x
			}
		}
		return nm
	}
	if lk.dir {
		// a table indexed by the key: each row's cell read by its key, no hash and no walk
		dn := u64(lk.slot.len)
		dmin := u64(lk.dmin)
		unsafe {
			for j in 0 .. rows {
				d := u64(pk[j]) - dmin
				mut x := -1
				if d < dn {
					x = ps[d] - 1
				}
				if x < 0 {
					nm++
				}
				pid[j] = x
			}
		}
		return nm
	}
	mut lo := 0
	for lo < rows {
		n := if rows - lo < fl_lookup_lane_rows { rows - lo } else { fl_lookup_lane_rows }
		unsafe {
			for j in 0 .. n {
				s := int(fm_hash(pk[lo + j]) & mask)
				hs[j] = s
				sv[j] = ps[s]
				kv[j] = pkeys[s]
			}
			for j in 0 .. n {
				k := pk[lo + j]
				mut x := -1
				if sv[j] != 0 {
					if kv[j] == k {
						if sv[j] > 0 {
							x = sv[j] - 1
						}
					} else {
						mut s := int((u64(hs[j]) + 1) & mask)
						for ps[s] != 0 {
							if pkeys[s] == k {
								if ps[s] > 0 {
									x = ps[s] - 1
								}
								break
							}
							s = int((u64(s) + 1) & mask)
						}
					}
				}
				if x < 0 {
					nm++
				}
				pid[lo + j] = x
			}
		}
		lo += n
	}
	return nm
}

// g_fl_tuple_lanes counts the chunks whose tuple-keyed lookup column was probed on raw lanes
// (fused_lookup_tuple_lane_test.v). fl_tuple_lane_off (CX_FUSED_TUPLE_LANE=0) and
// g_fl_tuple_lane_off (a test's): a row at a time through fl_lookup_find, as before
// (cx-core-code#309; a measurement reads both).
__global g_fl_tuple_lanes = u64(0)
__global g_fl_tuple_lane_off = false

const fl_tuple_lane_off = os.getenv('CX_FUSED_TUPLE_LANE') == '0'

// fl_tuple_lane_ok answers whether the key vectors `kvs` of a chunk of `rows` rows may probe `lk`
// through fl_lookup_tuple_lane: a table of tuples in its own slots (no join keys, none indexed by
// the key), a vector a part, each of ints with one cell a row and none missing.
fn fl_tuple_lane_ok(lk &FlLookup, kvs []FlVec, rows int) bool {
	if fl_tuple_lane_off || g_fl_tuple_lane_off || fl_lookup_lanes_off || lk.nk < 2
		|| kvs.len != lk.nk || !isnil(lk.jk) || lk.dir || lk.slot.len == 0
		|| lk.keys.len != lk.slot.len * lk.nk || u64(lk.slot.len) != lk.mask + 1 {
		return false
	}
	for kv in kvs {
		if kv.vk != .int_ || kv.miss.len > 0 || kv.ints.len < rows {
			return false
		}
	}
	return true
}

// fl_tuple_bits0_off (CX_FUSED_TUPLE_BITS0=0) and g_fl_tuple_bits0_off (a test's): every row's tuple
// hashed and probed, as before (cx-core-code#273 piece 150; a measurement reads both).
// g_fl_tuple_bits0 counts the chunks whose probe read the first parts' bits.
__global g_fl_tuple_bits0 = u64(0)
__global g_fl_tuple_bits0_off = false

const fl_tuple_bits0_off = os.getenv('CX_FUSED_TUPLE_BITS0') == '0'

// fl_tuple_bits0_span_max: the widest first-part span given bits (2 MB of bits)
const fl_tuple_bits0_span_max = u64(1) << 24

// fl_tuple_bits0_of answers tuple table `lk`'s first-part bits (fl_tuple_lane_ok's table): the
// words, the span's first value and its width; nil while another worker makes them, when the span
// is too wide, or when the bits are off. The first caller makes them from the table's own cells:
// every occupied slot's first part, whether its value reads absent or not (a row the bits pass is
// probed as before).
@[direct_array_access]
fn fl_tuple_bits0_of(lk &FlLookup) (&u64, i64, u64) {
	if fl_tuple_bits0_off || g_fl_tuple_bits0_off {
		return unsafe { nil }, 0, 0
	}
	mut m := unsafe { lk }
	if stdatomic.load_u64(&m.t0ok) == 0 {
		if C.atomic_fetch_add_u64(voidptr(&m.t0st), 1) != 0 {
			return unsafe { nil }, 0, 0
		}
		nk := lk.nk
		mut lo := i64(max_i64)
		mut hi := i64(min_i64)
		for s in 0 .. lk.slot.len {
			if lk.slot[s] != 0 {
				a := lk.keys[s * nk]
				lo = if a < lo { a } else { lo }
				hi = if a > hi { a } else { hi }
			}
		}
		if lo <= hi && u64(hi) - u64(lo) < fl_tuple_bits0_span_max {
			span := u64(hi) - u64(lo) + 1
			mut bits := []u64{len: int((span + 63) >> 6)}
			for s in 0 .. lk.slot.len {
				if lk.slot[s] != 0 {
					x := u64(lk.keys[s * nk]) - u64(lo)
					bits[x >> 6] |= u64(1) << (x & 63)
				}
			}
			m.t0bits = bits
			m.t0lo = lo
			m.t0span = span
		}
		stdatomic.store_u64(&m.t0ok, 1)
	}
	if m.t0bits.len == 0 {
		return unsafe { nil }, 0, 0
	}
	return unsafe { &u64(m.t0bits.data) }, m.t0lo, m.t0span
}

// fl_lookup_tuple_lane answers, for each of the `rows` rows whose key is the tuple of its cells in
// `kvs` (fl_tuple_lane_ok), the value index fl_lookup_find answers for it in `lk`, or -1 for a
// tuple the table does not hold or whose value reads absent, into `pid`; and how many rows
// answered -1. The parts are read from their vectors in place and hashed as fl_lookup_hash hashes
// them; a slot's cells are compared in place.
@[direct_array_access]
fn fl_lookup_tuple_lane(lk &FlLookup, kvs []FlVec, rows int, pid &int) int {
	ps := unsafe { &int(lk.slot.data) }
	pkeys := unsafe { &i64(lk.keys.data) }
	mask := lk.mask
	nk := lk.nk
	mut nm := 0
	// piece 150 (tuple_bits0): a row whose first part has no bit is absent, unhashed
	pb, t0lo, t0span := fl_tuple_bits0_of(lk)
	if !isnil(pb) {
		stdatomic.add_u64(&g_fl_tuple_bits0, 1)
	}
	if nk == 2 {
		p0 := unsafe { &i64(kvs[0].ints.data) }
		p1 := unsafe { &i64(kvs[1].ints.data) }
		unsafe {
			for i in 0 .. rows {
				a := p0[i]
				if !isnil(pb) {
					u := u64(a) - u64(t0lo)
					if u >= t0span || (pb[u >> 6] >> (u & 63)) & 1 == 0 {
						nm++
						pid[i] = -1
						continue
					}
				}
				b := p1[i]
				h := fm_hash(i64(fm_hash(a) ^ (u64(b) * 0x9e3779b97f4a7c15)))
				mut s := int(h & mask)
				mut x := -1
				for ps[s] != 0 {
					if pkeys[2 * s] == a && pkeys[2 * s + 1] == b {
						if ps[s] > 0 {
							x = ps[s] - 1
						}
						break
					}
					s = int((u64(s) + 1) & mask)
				}
				if x < 0 {
					nm++
				}
				pid[i] = x
			}
		}
		return nm
	}
	mut pp := []&i64{len: nk, init: unsafe { nil }}
	for q in 0 .. nk {
		pp[q] = unsafe { &i64(kvs[q].ints.data) }
	}
	unsafe {
		for i in 0 .. rows {
			if !isnil(pb) {
				u := u64(pp[0][i]) - u64(t0lo)
				if u >= t0span || (pb[u >> 6] >> (u & 63)) & 1 == 0 {
					nm++
					pid[i] = -1
					continue
				}
			}
			mut h := fm_hash(pp[0][i])
			for q in 1 .. nk {
				h = fm_hash(i64(h ^ (u64(pp[q][i]) * 0x9e3779b97f4a7c15)))
			}
			mut s := int(h & mask)
			mut x := -1
			for ps[s] != 0 {
				mut same := true
				for q in 0 .. nk {
					if pkeys[s * nk + q] != pp[q][i] {
						same = false
						break
					}
				}
				if same {
					if ps[s] > 0 {
						x = ps[s] - 1
					}
					break
				}
				s = int((u64(s) + 1) & mask)
			}
			if x < 0 {
				nm++
			}
			pid[i] = x
		}
	}
	return nm
}

// fl_lookup_direct_off (CX_FUSED_LOOKUP_DIRECT=0): a lookup column of a plain int key field copies
// its keys and keeps each row's value index, as it did (cx-core-code#309; a measurement reads both)
const fl_lookup_direct_off = os.getenv('CX_FUSED_LOOKUP_DIRECT') == '0'

// fl_lookup_direct is fl_lookup_vec for the lane's case (one int key, the table's own slots) when
// the key is a plain int field with no null (cx-core-code#309): the probe reads the key column's
// own cells — an eight-byte column in place, a narrower one widened a block of rows at a time on
// the stack — and each block's values are written from its value indexes as fl_lookup_vec writes
// them, so a chunk makes one array (the values; a text lookup's value indexes) where it made
// three (the keys as i64, the indexes, the values: 512 + 256 + 512 KB at 65,536 rows, each from
// the heap's large spans under one lock and zero-filled). none for any other lookup or key:
// fl_lookup_vec's own passes answer it.
@[direct_array_access]
fn fl_lookup_direct(ch &cx.Chunk, e FlExpr) ?FlVec {
	lk := e.lk
	if fl_lookup_direct_off || fl_lookup_lanes_off || e.kids.len != 1 || lk.nk != 1 || !isnil(lk.jk)
		|| lk.slot.len == 0 || !e.kids[0].is_field() || ch.rows == 0 {
		return none
	}
	c := ch.col(e.kids[0].field)
	w := c.width()
	p := c.values_ptr()
	if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
		|| w !in [1, 2, 4, 8] || isnil(p) {
		return none
	}
	rows := ch.rows
	mut kb := [fl_lookup_lane_rows]i64{}
	mut ib := [fl_lookup_lane_rows]int{}
	mut miss := []bool{}
	mut ids := []int{}
	mut f := []f64{}
	mut v := []i64{}
	if lk.text {
		ids = []int{len: rows}
	} else if lk.flt {
		f = []f64{len: rows}
	} else {
		v = []i64{len: rows}
	}
	vals := !lk.pres
	mut lo := 0
	for lo < rows {
		n := if rows - lo < fl_lookup_lane_rows { rows - lo } else { fl_lookup_lane_rows }
		mut nm := 0
		unsafe {
			if w == 8 {
				nm = fl_lookup_lane(lk, &(&i64(p))[lo], n, &ib[0])
			} else {
				if w == 1 {
					for j in 0 .. n {
						kb[j] = i64((&i8(p))[lo + j])
					}
				} else if w == 2 {
					for j in 0 .. n {
						kb[j] = i64((&i16(p))[lo + j])
					}
				} else {
					for j in 0 .. n {
						kb[j] = i64((&i32(p))[lo + j])
					}
				}
				nm = fl_lookup_lane(lk, &kb[0], n, &ib[0])
			}
		}
		if lk.text {
			for j in 0 .. n {
				x := ib[j]
				ids[lo + j] = if x < 0 { 0 } else { x }
			}
		} else if lk.flt {
			for j in 0 .. n {
				x := ib[j]
				if x >= 0 {
					f[lo + j] = lk.flts[x]
				}
			}
		} else {
			for j in 0 .. n {
				x := ib[j]
				if x >= 0 {
					if vals {
						v[lo + j] = lk.ints[x]
					}
				} else if lk.dflt {
					v[lo + j] = lk.dv // the [?else] default (dflt)
				}
			}
		}
		// a row the table does not hold is missing unless the default answers it
		if nm > 0 && !lk.dflt {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			for j in 0 .. n {
				if ib[j] < 0 {
					miss[lo + j] = true
				}
			}
		}
		lo += n
	}
	g_fl_lookup_lanes++
	g_fl_lookup_direct++
	if lk.text {
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	if lk.flt {
		return FlVec{
			vk:   .float_
			flts: f
			miss: miss
		}
	}
	if lk.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: lk.scale
			miss:  miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}

// fl_lookup_kept is fl_lookup_direct for a reader of only the rows kp[0 .. nk): the kept rows' keys
// are gathered a block at a time, probed (fl_lookup_lane) and each row's value written at its own
// row — the cells fl_lookup_direct writes for those rows; every other row's cell is 0 and not
// missing. none for a lookup or key fl_lookup_direct does not answer. `scr` (fused_scratch.v): the
// worker's own arrays for the values, the value indexes and the missing marks of a vector read
// inside the chunk's loop (nil: fresh ones; a float lookup's values are always fresh).
@[direct_array_access]
fn fl_lookup_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	lk := e.lk
	if fl_lookup_direct_off || fl_lookup_lanes_off || e.kids.len != 1 || lk.nk != 1 || !isnil(lk.jk)
		|| lk.slot.len == 0 || !e.kids[0].is_field() || ch.rows == 0 {
		return none
	}
	c := ch.col(e.kids[0].field)
	w := c.width()
	p := c.values_ptr()
	if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
		|| w !in [1, 2, 4, 8] || isnil(p) {
		return none
	}
	rows := ch.rows
	mut kb := [fl_lookup_lane_rows]i64{}
	mut ib := [fl_lookup_lane_rows]int{}
	mut miss := []bool{}
	mut ids := []int{}
	mut f := []f64{}
	mut v := []i64{}
	if lk.text {
		ids = fl_scr_int(scr, rows)
	} else if lk.flt {
		f = []f64{len: rows}
	} else {
		v = fl_scr_i64(scr, rows)
	}
	vals := !lk.pres
	mut lo := 0
	for lo < nk {
		n := if nk - lo < fl_lookup_lane_rows { nk - lo } else { fl_lookup_lane_rows }
		mut nm := 0
		unsafe {
			if w == 8 {
				for j in 0 .. n {
					kb[j] = (&i64(p))[kp[lo + j]]
				}
			} else if w == 1 {
				for j in 0 .. n {
					kb[j] = i64((&i8(p))[kp[lo + j]])
				}
			} else if w == 2 {
				for j in 0 .. n {
					kb[j] = i64((&i16(p))[kp[lo + j]])
				}
			} else {
				for j in 0 .. n {
					kb[j] = i64((&i32(p))[kp[lo + j]])
				}
			}
			nm = fl_lookup_lane(lk, &kb[0], n, &ib[0])
			if lk.text {
				for j in 0 .. n {
					x := ib[j]
					ids[kp[lo + j]] = if x < 0 { 0 } else { x }
				}
			} else if lk.flt {
				for j in 0 .. n {
					x := ib[j]
					if x >= 0 {
						f[kp[lo + j]] = lk.flts[x]
					}
				}
			} else {
				for j in 0 .. n {
					x := ib[j]
					if x >= 0 {
						if vals {
							v[kp[lo + j]] = lk.ints[x]
						}
					} else if lk.dflt {
						v[kp[lo + j]] = lk.dv // the [?else] default (dflt)
					}
				}
			}
			// a row the table does not hold is missing unless the default answers it
			if nm > 0 && !lk.dflt {
				if miss.len == 0 {
					miss = fl_scr_bool(scr, rows)
				}
				for j in 0 .. n {
					if ib[j] < 0 {
						miss[kp[lo + j]] = true
					}
				}
			}
		}
		lo += n
	}
	g_fl_kept_vecs++
	if lk.text {
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	if lk.flt {
		return FlVec{
			vk:   .float_
			flts: f
			miss: miss
		}
	}
	if lk.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: lk.scale
			miss:  miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}

// fl_lookup_vec is lookup kernel `e` over chunk `ch`: its key (its parts, lever 15) read by each
// row, the value an int, a decimal mantissa or a text index; a row whose key is missing, or that the
// table does not hold, marked in `miss`.
fn fl_lookup_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	if d := fl_lookup_direct(ch, e) {
		return d
	}
	mut kvs := []FlVec{cap: e.kids.len}
	for k in e.kids {
		kv := fl_vec(ch, k)?
		if kv.vk != .int_ {
			return none
		}
		kvs << kv
	}
	rows := ch.rows
	lk := e.lk
	mut miss := []bool{}
	mut ids := []int{len: rows}
	mut parts := []i64{len: kvs.len}
	// cx-core-code#309: one int key, every row's present, the table's own slots — the probe on raw
	// lanes (fl_lookup_lane); a row the table does not hold is the default's (dflt) or missing
	mut lane := kvs.len == 1 && lk.nk == 1 && isnil(lk.jk) && kvs[0].miss.len == 0 && lk.slot.len > 0
		&& !fl_lookup_lanes_off
	// cx-core-code#309 (q20's $holders): a tuple of int parts, every row's present, the table's own
	// slots — the probe on the parts' raw lanes (fl_lookup_tuple_lane), the rows it does not hold
	// marked as the one-key lane marks them
	tlane := !lane && fl_tuple_lane_ok(lk, kvs, rows)
	if lane || tlane {
		pid := unsafe { &int(ids.data) }
		mut nm := 0
		if tlane {
			nm = fl_lookup_tuple_lane(lk, kvs, rows, pid)
			g_fl_tuple_lanes++
			lane = true
		} else {
			nm = fl_lookup_lane(lk, unsafe { &i64(kvs[0].ints.data) }, rows, pid)
			g_fl_lookup_lanes++
		}
		if nm > 0 && lk.dflt {
			for i in 0 .. rows {
				unsafe {
					if pid[i] < 0 {
						pid[i] = -2
					}
				}
			}
		} else if nm > 0 {
			miss = []bool{len: rows}
			pm := unsafe { &bool(miss.data) }
			for i in 0 .. rows {
				unsafe {
					if pid[i] < 0 {
						pm[i] = true
					}
				}
			}
		}
	}
	for i in 0 .. rows {
		if lane {
			break
		}
		mut x := -1
		mut kmiss := false
		for q, kv in kvs {
			if kv.miss.len > 0 && kv.miss[i] {
				kmiss = true
				break
			}
			parts[q] = kv.ints[i]
		}
		if !kmiss {
			x = fl_lookup_find(lk, parts)
		}
		if x < 0 && !kmiss && lk.dflt {
			x = -2 // the [?else] default (dflt)
		} else if x < 0 {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			miss[i] = true
			x = -1
		}
		ids[i] = x
	}
	if lk.text {
		for i in 0 .. rows {
			if ids[i] < 0 {
				ids[i] = 0
			}
		}
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	if lk.flt {
		mut f := []f64{len: rows}
		pf := unsafe { &f64(f.data) }
		pl := unsafe { &f64(lk.flts.data) }
		pid := unsafe { &int(ids.data) }
		for i in 0 .. rows {
			unsafe {
				if pid[i] >= 0 {
					pf[i] = pl[pid[i]]
				}
			}
		}
		return FlVec{
			vk:   .float_
			flts: f
			miss: miss
		}
	}
	mut v := []i64{len: rows}
	pv := unsafe { &i64(v.data) }
	pli := unsafe { &i64(lk.ints.data) }
	pid := unsafe { &int(ids.data) }
	vals := !lk.pres
	for i in 0 .. rows {
		unsafe {
			if pid[i] >= 0 && vals {
				pv[i] = pli[pid[i]]
			} else if pid[i] == -2 {
				pv[i] = lk.dv
			}
		}
	}
	if lk.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: lk.scale
			miss:  miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}

// g_fl_tuple_scr counts the chunks whose map read by a tuple of int fields went in the worker's
// arrays (fl_lookup_tuple_scr; fused_tuple_scr_test.v). fl_tuple_scr_env_off (CX_FUSED_TUPLE_SCR=0)
// and g_fl_tuple_scr_off (a test's): fl_vec's fresh arrays, as before (cx-core-code#309; a
// measurement reads both).
__global g_fl_tuple_scr = u64(0)
__global g_fl_tuple_scr_off = false

const fl_tuple_scr_env_off = os.getenv('CX_FUSED_TUPLE_SCR') == '0'

// fl_lookup_tuple_scr is fl_lookup_vec's tuple lane for a read inside a worker's chunk loop (`scr`,
// fused_scratch.v): a lookup whose every key part is an int field with no null cell reads the
// parts (fl_scr_int_field), the value indexes, the missing marks and the int values into the
// worker's own arrays — the cells fl_lookup_vec writes, every row of the chunk — and probes on
// the parts' lanes (fl_lookup_tuple_lane); a float lookup's values are fresh, as fl_lookup_kept's.
// none — no scratch, a part that is no int field, a table the tuple lane does not read — and
// fl_vec answers.
@[direct_array_access]
fn fl_lookup_tuple_scr(ch &cx.Chunk, e FlExpr, scr voidptr) ?FlVec {
	if isnil(scr) || isnil(e.lk) || fl_tuple_scr_env_off || g_fl_tuple_scr_off || e.kids.len < 2
		|| ch.rows == 0 {
		return none
	}
	lk := e.lk
	if lk.nk != e.kids.len || !isnil(lk.jk) {
		return none
	}
	for k in e.kids {
		if !k.is_field() {
			return none
		}
	}
	rows := ch.rows
	mut kvs := []FlVec{cap: e.kids.len}
	for k in e.kids {
		kvs << fl_scr_int_field(ch, k, scr) or { return none }
	}
	if !fl_tuple_lane_ok(lk, kvs, rows) {
		return none
	}
	mut ids := fl_scr_int(scr, rows)
	pid := unsafe { &int(ids.data) }
	nm := fl_lookup_tuple_lane(lk, kvs, rows, pid)
	g_fl_tuple_lanes++
	mut miss := []bool{}
	if nm > 0 && lk.dflt {
		for i in 0 .. rows {
			unsafe {
				if pid[i] < 0 {
					pid[i] = -2
				}
			}
		}
	} else if nm > 0 {
		miss = fl_scr_bool(scr, rows)
		pm := unsafe { &bool(miss.data) }
		for i in 0 .. rows {
			unsafe {
				if pid[i] < 0 {
					pm[i] = true
				}
			}
		}
	}
	stdatomic.add_u64(&g_fl_tuple_scr, 1)
	if lk.text {
		for i in 0 .. rows {
			unsafe {
				if pid[i] < 0 {
					pid[i] = 0
				}
			}
		}
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	if lk.flt {
		// (piece P19 stmt-scratch-tmp: a comparison operand's floats are the arena's)
		mut f := if st_cmp_on() { st_tmp[f64](rows) } else { []f64{len: rows} }
		pf := unsafe { &f64(f.data) }
		pl := unsafe { &f64(lk.flts.data) }
		for i in 0 .. rows {
			unsafe {
				if pid[i] >= 0 {
					pf[i] = pl[pid[i]]
				}
			}
		}
		return FlVec{
			vk:   .float_
			flts: f
			miss: miss
		}
	}
	v := fl_scr_i64(scr, rows)
	pv := unsafe { &i64(v.data) }
	pli := unsafe { &i64(lk.ints.data) }
	vals := !lk.pres
	for i in 0 .. rows {
		unsafe {
			if pid[i] >= 0 && vals {
				pv[i] = pli[pid[i]]
			} else if pid[i] == -2 {
				pv[i] = lk.dv
			}
		}
	}
	if lk.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: lk.scale
			miss:  miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}

// g_fl_pre_gets counts the walker's [$map:get] reads fl_pre_get answered from a lazy map's table
// (fused_pre_get_test.v). fl_pre_get_off (CX_FUSED_PRE_GET=0) and g_fl_pre_get_off (a test's): the
// read makes the map's entries, as before (cx-core-code#309; a measurement reads both).
__global g_fl_pre_gets = u64(0)
__global g_fl_pre_get_off = false

const fl_pre_get_off = os.getenv('CX_FUSED_PRE_GET') == '0'

// g_fl_pre_misses counts the walker's [$map:get] reads of a key a full table does not hold that
// fl_pre_get answered absent (piece 86, fused_pre_get_test.v). fl_pre_miss_env_off
// (CX_FUSED_PRE_MISS=0) and g_fl_pre_miss_off (a test's): the read makes the map's entries, as
// before (a measurement reads both).
__global g_fl_pre_misses = u64(0)
__global g_fl_pre_miss_off = false

const fl_pre_miss_env_off = os.getenv('CX_FUSED_PRE_MISS') == '0'

// fl_pre_get answers the walker's [$map:get M K] from the lookup table a fused pass kept beside
// LAZY map `mv` (fl_pre_put) when `key` is an int the table holds with a value: the value the
// map's entry holds — the int, the float, or the text's node, as the lazy source makes them — with
// no entry or index made (cx-core-code#309, TPC-H q07: the walker binds a grouping's lookups again
// for each group's first row, and those few reads made every entry of two maps of 1.5 million
// keys). none — the read is the entries', as before — for a map that is not lazy or keeps no such
// table (a presence table, a join's, a tuple key's, decimals), a key that is no plain int, and a
// key the table does not hold or holds as absent.
fn fl_pre_get(mv cx.Node, key cx.Node) ?cx.Node {
	if fl_pre_get_off || g_fl_pre_get_off || !mv.is_map_node() || !cx.map_is_lazy(mv) {
		return none
	}
	if !key.is_scalar_node() || key.scalar_kind() != .int_type || !key.scalar_value().is_int() {
		return none
	}
	lk := fl_pre_peek(mv)?
	// cx-core-code#309 piece 87: a text value map's row table — the key's row, its cell the entry's
	// value; a key it does not hold goes to the entries, as before
	tz := lk.trow
	if !isnil(tz) {
		mut parts := []i64{len: 1}
		r := fm_rec_row(tz, key.scalar_value().int_value(), mut parts)
		if r < 0 {
			return none
		}
		node := fm_text_row_cell(tz.l, lk.tvf, r)?
		g_fl_pre_gets++
		return node
	}
	if lk.nk != 1 || lk.pres || lk.dflt || lk.dec || !isnil(lk.jk) || !isnil(lk.sp)
		|| lk.slot.len == 0 {
		return none
	}
	x := fl_lookup_find(lk, [key.scalar_value().int_value()])
	if x < 0 {
		// cx-core-code#309 piece 86: a table of every key its map holds answers a key it does not
		// hold with the map's absence — map_native_get's, with no entry made
		if lk.full && !fl_pre_miss_env_off && !g_fl_pre_miss_off {
			g_fl_pre_misses++
			return fp_mk_seq([])
		}
		return none
	}
	if lk.text {
		if x >= lk.nodes.len {
			return none
		}
		g_fl_pre_gets++
		return lk.nodes[x]
	}
	if lk.flt {
		if x >= lk.flts.len {
			return none
		}
		g_fl_pre_gets++
		return cx.mk_float(lk.flts[x])
	}
	if x >= lk.ints.len {
		return none
	}
	g_fl_pre_gets++
	return cx.mk_int(lk.ints[x])
}

// fl_has_ext reports whether kernel `e` reads a lookup or a text slice (fused_slice.v): kernels
// the aggregate kernels and the arithmetic do not read.
fn fl_has_ext(e FlExpr) bool {
	if !isnil(e.lk) || !isnil(e.slc) {
		return true
	}
	for k in e.kids {
		if fl_has_ext(k) {
			return true
		}
	}
	return false
}

// FlCmp is a [where]'s [OP A B] (`neg`: its [not …]) of two kernel operands, each a column kernel or
// a literal: an int (`ci`) or a text (`ct`); OP = (a lookup's, lever 6) or, lever 9, any of
// sf_select_ops — two fields among them —, ints ordered by value and texts by code point as the
// selection orders them (sf_cmp_i64, sf_cmp_text).
struct FlCmp {
	a   FlOperand
	b   FlOperand
	neg bool
	op  int // sf_op's code (lever 9): = < <= > >= !=
	// pres (cx-core-code#272, q20's [$present [$map:get $shipped ($x.ps_partkey, $x.ps_suppkey)]]):
	// [$present A] of a lookup A — a row is kept when A holds a value (its [not …]: when it does not)
	pres bool
}

struct FlOperand {
	is_c  bool
	c_txt bool
	ci    i64
	ct    string
	e     FlExpr
}

// fl_cmp_of answers [where] `e` as an equality of two kernel operands, or none.
fn fl_cmp_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlCmp {
	mut x := e
	mut neg := false
	if nt := sf_elem_bool(e, ['not'], 1) {
		if nt.items().len != 1 || fused_name_rebound('not', env) {
			return none
		}
		x = nt.items()[0]
		neg = true
	}
	if pc := sp_call(x, ['present', '\$present'], 1) {
		// cx-core-code#272 (q20): a probe of a lookup the selection's probe does not read (a
		// compound key) — the lookup's missing rows are the ones [$present] answers false for
		if sp_rebound('present', env) {
			return none
		}
		lx := fl_lookup_of(pc.args()[0], bind, keys, l, names, exprs, env)?
		if isnil(lx.lk) || lx.lk.dflt || !isnil(lx.lk.jk) {
			return none
		}
		return FlCmp{
			a:    FlOperand{
				e: lx
			}
			b:    FlOperand{
				is_c: true
			}
			neg:  neg
			pres: true
		}
	}
	c := fl_cmp_parse(x, neg, bind, keys, l, names, exprs, env)?
	// a field against a literal is the selection's; two fields (lever 9), or a lookup, are the comparison's
	if !fl_operand_reads_lookup(c.a) && !fl_operand_reads_lookup(c.b) && (c.a.is_c || c.b.is_c) {
		return none
	}
	return c
}

// fl_cmp_parse answers comparison `x` ([OP A B] of sf_select_ops, the program not rebinding OP) of two
// kernel operands, not both literals, or none (a [where]'s and an [?if] condition's leaf, lever 11).
fn fl_cmp_parse(x cx.ProgramNode, neg bool, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlCmp {
	eq := sf_elem(x, sf_select_ops) or { return none }
	if eq.items().len != 2 || fused_name_rebound(eq.name(), env) {
		return none
	}
	a := fl_operand_of(eq.items()[0], bind, keys, l, names, exprs, env)?
	b := fl_operand_of(eq.items()[1], bind, keys, l, names, exprs, env)?
	if a.is_c && b.is_c {
		return none
	}
	return FlCmp{
		a:   a
		b:   b
		neg: neg
		op:  sf_op(eq.name())
	}
}

fn fl_operand_reads_lookup(o FlOperand) bool {
	return !o.is_c && fl_has_ext(o.e)
}

fn fl_operand_of(n cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlOperand {
	if n is cx.ProgramLiteral && (n as cx.ProgramLiteral).kind != .cx_element {
		lit := n as cx.ProgramLiteral
		if lit.kind == .int_lit {
			return FlOperand{
				is_c: true
				ci:   lit.int_val()
			}
		}
		if lit.kind == .string_lit {
			return FlOperand{
				is_c:  true
				c_txt: true
				ct:    lit.str_val()
			}
		}
		return none
	}
	f := fl_field_of(n, bind, keys)
	if f >= 0 {
		return FlOperand{
			e: FlExpr{
				field: f
			}
		}
	}
	if n is cx.ProgramBinding {
		b := n as cx.ProgramBinding
		// a binding, or a joined record's field (fl_bound_index)
		j := fl_bound_index(b, names)
		if j < 0 {
			return none
		}
		x := exprs[j]
		if !isnil(x.lk) || x.is_field() {
			return FlOperand{
				e: x
			}
		}
		return none
	}
	if x := fl_lookup_of(n, bind, keys, l, names, exprs, env) {
		return FlOperand{
			e: x
		}
	}
	// cx-core-code#272 (q20's [* 0.5e0 [$map:get $shipped (…)]]): + - * of fields, literals and
	// lookups (fl_term_of), the operator not rebound — read as fl_arith_vec folds it, its missing
	// rows marked
	op, _ := fl_arith_args(n)?
	if fused_name_rebound(op.ascii_str(), env) {
		return none
	}
	for aop in fl_arith_ops {
		if fused_name_rebound(aop, env) {
			return none
		}
	}
	t := fl_term_of(n, bind, keys, names, exprs, false, l, env)?
	if t.op == 0 {
		return none
	}
	return FlOperand{
		e: t
	}
}

// FlCmpVec is a comparison's operands over a chunk.
struct FlCmpVec {
mut:
	pres bool
	neg bool
	op  int
	a   FlOperand
	b   FlOperand
	va  FlVec
	vb  FlVec
}

fn fl_cmp_vecs(ch &cx.Chunk, cmps []FlCmp) ?[]FlCmpVec {
	return fl_cmp_vecs_kept(ch, cmps, unsafe { nil }, ch.rows)
}

// fl_cmp_vecs_kept is fl_cmp_vecs for a reader of only the rows kp[0 .. nk) (fl_vec_kept).
fn fl_cmp_vecs_kept(ch &cx.Chunk, cmps []FlCmp, kp &int, nk int) ?[]FlCmpVec {
	return fl_cmp_vecs_kept_scr(ch, cmps, kp, nk, unsafe { nil })
}

// fl_cmp_vecs_kept_scr is fl_cmp_vecs_kept with the operands' vectors in the worker's own arrays
// (fl_vec_kept_scr; `scr` nil: fresh ones).
fn fl_cmp_vecs_kept_scr(ch &cx.Chunk, cmps []FlCmp, kp &int, nk int, scr voidptr) ?[]FlCmpVec {
	return fl_cmp_vecs_narrow(ch, cmps, kp, nk, scr)?.cvs
}

// fl_cmp_vecs_narrow is fl_cmp_vecs_kept_scr with the rows its leading presence comparisons kept
// (piece 152, FlCmpNarrow; fused_cmp_narrow.v).
fn fl_cmp_vecs_narrow(ch &cx.Chunk, cmps []FlCmp, kp &int, nk int, scr voidptr) ?FlCmpNarrow {
	mut out := []FlCmpVec{cap: cmps.len}
	mut pre := 0
	// piece 151 (cmp_narrow, fused_cmp_narrow.v): the rows a comparison is read at — those every
	// presence comparison before it kept (fl_scan reads a row's comparisons in order and stops at
	// the first that drops it)
	mut np := unsafe { kp }
	mut nn := nk
	for ci, c in cmps {
		mut cv := FlCmpVec{
			neg: c.neg
			op:  c.op
			a:   c.a
			b:   c.b
		}
		cv.pres = c.pres
		if !c.a.is_c {
			cv.va = fl_cmp_operand(ch, c.a.e, np, nn, scr)?
			if !c.pres && cv.va.vk != .int_ && cv.va.vk != .text && cv.va.vk != .float_ {
				return none
			}
		}
		if !c.b.is_c {
			cv.vb = fl_cmp_operand(ch, c.b.e, np, nn, scr)?
			if cv.vb.vk != .int_ && cv.vb.vk != .text && cv.vb.vk != .float_ {
				return none
			}
		}
		out << cv
		// piece 152: a leading presence comparison narrows the rows even when it is the last
		lead := ci == pre && fl_narrow_rows_on()
		if c.pres && !c.a.is_c && (ci + 1 < cmps.len || lead) && fl_cmp_narrow_on() {
			np, nn = fl_cmp_narrowed(ch, unsafe { &out[ci] }, np, nn, scr)
			if lead {
				pre++
			}
		}
	}
	return FlCmpNarrow{
		cvs: out
		kp:  np
		nk:  nn
		pre: pre
	}
}

// fl_operand_text answers row i's text of an operand; fl_operand_is_text whether it is a text.
@[inline]
fn fl_operand_is_text(o &FlOperand, v &FlVec) bool {
	return if o.is_c { o.c_txt } else { v.vk == .text }
}

@[inline]
fn fl_operand_text(o &FlOperand, v &FlVec, i int) string {
	if o.is_c {
		return o.ct
	}
	if v.lids.len > 0 {
		return v.ltxt[v.lids[i]]
	}
	if v.dnode.len > 0 {
		return v.col.dictionary() or { return '' }.text_at(v.col.dict_index(i))
	}
	return v.col.text_at(i)
}

@[inline]
fn fl_operand_int(o &FlOperand, v &FlVec, i int) i64 {
	return if o.is_c { o.ci } else { v.ints[i] }
}

// fl_operand_num answers row i's number of an int or float operand as an f64 (`is_f`: a float), or
// none for a NaN or an int no f64 holds exactly.
@[inline]
fn fl_operand_num(o &FlOperand, v &FlVec, i int, is_f bool) ?f64 {
	if is_f {
		x := v.flts[i]
		if x != x {
			return none
		}
		return x
	}
	n := fl_operand_int(o, v, i)
	if n < -(i64(1) << 53) || n > (i64(1) << 53) {
		return none
	}
	return f64(n)
}

// fl_cmp_keeps answers whether row i passes comparison `c`: 1 kept, 0 dropped, -1 the walker's to
// decide (a missing value, operands of two kinds).
@[inline]
fn fl_cmp_keeps(c &FlCmpVec, i int) int {
	if c.pres {
		held := c.va.miss.len == 0 || !c.va.miss[i]
		return if held != c.neg { 1 } else { 0 }
	}
	if (!c.a.is_c && c.va.miss.len > 0 && c.va.miss[i])
		|| (!c.b.is_c && c.vb.miss.len > 0 && c.vb.miss[i]) {
		return -1
	}
	at := fl_operand_is_text(&c.a, &c.va)
	bt := fl_operand_is_text(&c.b, &c.vb)
	if at != bt {
		return -1
	}
	af := !c.a.is_c && c.va.vk == .float_
	bf := !c.b.is_c && c.vb.vk == .float_
	r := if at {
		sf_cmp_text(fl_operand_text(&c.a, &c.va, i), fl_operand_text(&c.b, &c.vb, i))
	} else if af || bf {
		// cx-core-code#272: a float against an int or a float — the walker's exact order; an int
		// past 2^53 in magnitude (no f64 holds it) or a NaN is the walker's to decide
		x := fl_operand_num(&c.a, &c.va, i, af) or { return -1 }
		y := fl_operand_num(&c.b, &c.vb, i, bf) or { return -1 }
		sf_cmp_f64(x, y)
	} else {
		sf_cmp_i64(fl_operand_int(&c.a, &c.va, i), fl_operand_int(&c.b, &c.vb, i))
	}
	return if sf_holds(c.op, r) != c.neg { 1 } else { 0 }
}

// fl_else_lookup_of answers `d` as [?else [$map:get $M K] D] (cx-core-code#272, TPC-H q13): an
// int-valued lookup (fl_lookup_of: not a text, decimal, float or join presence) and D an int
// literal, read as the lookup whose absent rows answer D (FlLookup.dflt) — or none: another
// directive, a step on it, another slot count, a default that is no int literal, a lookup of other
// values.
fn fl_else_lookup_of(d cx.ProgramDirective, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlExpr {
	if d.name != 'else' || d.path().len > 0 || d.slots().len != 2 || d.slots().any(it.kind != .positional) {
		return none
	}
	dv := sf_int_lit(d.slots()[1].value)?
	if d.slots()[0].value is cx.ProgramDirective {
		return none
	}
	mut x := fl_lookup_of(d.slots()[0].value, bind, keys, l, names, exprs, env)?
	if isnil(x.lk) || x.lk.text || x.lk.dec || x.lk.flt || x.lk.pres || !isnil(x.lk.jk) {
		return none
	}
	// a copy: the table may be the map's shared one (fl_pre_find)
	lk := &FlLookup{
		...*x.lk
		dflt: true
		dv:   dv
	}
	return FlExpr{
		...x
		lk: lk
	}
}
