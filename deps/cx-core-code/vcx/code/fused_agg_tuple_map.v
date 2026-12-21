@[has_globals]
module code

import cx
import os

// fused_agg_tuple_map.v — cx-core-code#309 (TPC-H q20's $shipped): a [?to-map] of a grouping by a
// tuple of int fields, its pairs ($key, X) with X an int or a float the aggregate kernels fold, is
// a LAZY map with the lookup table fl_lookup_table would make of its entries kept beside it
// (fl_pre_put) — fa_int_to_map's answer for a key of two or more parts. The yield's $key is a
// sequence the kernels do not make: such a grouping left them (fused_agg.v's sequence yield takes
// $key only when it is one part), the grouped pass found the groups, the walker yielded a sequence
// a group, [?to-map] made a canonical key image, an entry and the map's index a group, and the
// kernel that next read [$map:get M (A, B)] read every image back into ints. Here the groups'
// tuples — each part's int cell at the group's first row — are placed once in the table the
// kernels read; the entries, each the one [?to-map] builds for a sequence key (cx.map_key_id_of's
// kind and image, cx.mk_entry_kind), are made only when another read needs them.

// g_fa_tuple_maps counts the maps fa_tuple_to_map answered (fused_agg_tuple_map_test.v).
// fa_tuple_map_off (CX_FUSED_AGG_TUPLE_MAP=0) and g_fa_tuple_map_off (a test's): such a grouping
// leaves the aggregate kernels at its yield, as before (a measurement reads both).
__global g_fa_tuple_maps = u64(0)
__global g_fa_tuple_map_off = false

const fa_tuple_map_off = os.getenv('CX_FUSED_AGG_TUPLE_MAP') == '0'

// FaTupleKV is the source of the lazy map fa_tuple_to_map answers: the groups' tuples in the
// answer's order (`nk` ints a group) and each one's int or float.
struct FaTupleKV {
	nk   int
	keys []i64
	ints []i64
	flts []f64
	flt  bool
}

fn (z FaTupleKV) lazy_entries() []cx.MapEntry {
	n := if z.nk > 0 { z.keys.len / z.nk } else { 0 }
	mut es := []cx.MapEntry{cap: n}
	for i in 0 .. n {
		mut parts := []cx.Node{cap: z.nk}
		for q in 0 .. z.nk {
			parts << cx.mk_int(z.keys[i * z.nk + q])
		}
		// the walker's compound key (eval_to_map_directive, CKEY-1): the sequence of the ints by
		// its canonical kind and image
		ck_kind, ck_image := cx.map_key_id_of(cx.mk_sequence_node(cx.SequenceNode{ items: parts })) or {
			panic('cx-core-code fused_agg_tuple_map.v: a tuple of ints is no map key: ${err.msg()}')
		}
		es << cx.mk_entry_kind(ck_kind, ck_image, if z.flt {
			cx.mk_float(z.flts[i])
		} else {
			cx.mk_int(z.ints[i])
		})
	}
	return es
}

// fa_tuple_map_site answers whether grouping `f`, planned as `fp` up to its yield, is the one
// source of the [?to-map] being evaluated (g_fa_map_comp) with a key of two or more int parts — the
// place a yield ($key, FOLD) is the map fa_tuple_to_map answers.
fn fa_tuple_map_site(f cx.ProgramForComp, fp &FaPlan) bool {
	if fa_tuple_map_off || g_fa_tuple_map_off || !fp.tuple || fp.parts.len < 2
		|| fp.kdict.len != fp.parts.len || fp.ktext.len != fp.parts.len || isnil(g_fa_map_comp)
		|| g_fa_map_comp != voidptr(f.clauses.data) || f.outer_form != .sequence || f.path.len != 0 {
		return false
	}
	for q in 0 .. fp.parts.len {
		if fp.kdict[q] || fp.ktext[q] {
			return false
		}
	}
	return true
}

// fa_tuple_fold answers whether output `oi` (no alias) is an int or a float one fold answers for
// every group: the count, a distinct count, a sum, a max or a min.
fn fa_tuple_fold(fp &FaPlan, oi int) bool {
	return fp.outs[oi].op in [.count, .ndistinct, .sum, .max, .min]
}

// fa_tuple_to_map answers the map [?to-map] builds of the grouping's pairs ($key, X) — the key a
// tuple of fp.parts.len int fields, X output `x1` (fa_tuple_fold) — for the groups in order `ord`:
// a lazy map, its table one slot a tuple as fl_lookup_table places them (fl_lookup_hash), the
// values in the answer's order. none — no group, a part's cell that is no valid int, a tuple twice
// (never a grouping's) — and the walker answers.
@[direct_array_access]
fn fa_tuple_to_map(l &cx.ShapedRecordList, fp &FaPlan, g &FaGroups, answers []&FaAnswer, x1 int, ord []int) ?cx.Node {
	n := ord.len
	nk := fp.parts.len
	if n == 0 || nk < 2 {
		return none
	}
	mut keys := []i64{len: n * nk}
	mut rows := []int{cap: cx.chunk_rows_max}
	for lo := 0; lo < n; lo += cx.chunk_rows_max {
		hi := if lo + cx.chunk_rows_max < n { lo + cx.chunk_rows_max } else { n }
		rows.clear()
		for i in lo .. hi {
			rows << g.first[ord[i]]
		}
		for q in 0 .. nk {
			col := l.gather_field(fp.parts[q], rows) or { return none }
			if col.kind() != .integer || col.scalar_type() != .int_type || !col.all_valid() {
				return none
			}
			for i in 0 .. hi - lo {
				keys[(lo + i) * nk + q] = col.int_value(i)
			}
		}
	}
	isint := fa_out_int(fp, x1)
	mut ints := []i64{}
	mut flts := []f64{}
	if isint {
		ints = []i64{len: n}
		for i in 0 .. n {
			ints[i] = fa_int_at(fp, g, answers, x1, ord[i])
		}
	} else {
		flts = []f64{len: n}
		for i in 0 .. n {
			flts[i] = fa_flt_at(fp, g, answers, x1, ord[i])
		}
	}
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut p := &FlLookup{
		nk:   nk
		mask: u64(size - 1)
		keys: []i64{len: size * nk}
		slot: []int{len: size}
		ints: ints
		flts: flts
		flt:  !isint
	}
	mut parts := []i64{len: nk}
	for i in 0 .. n {
		for q in 0 .. nk {
			parts[q] = keys[i * nk + q]
		}
		mut s := int(fl_lookup_hash(parts) & p.mask)
		for p.slot[s] != 0 {
			if fl_lookup_key_is(p, s, parts) {
				return none // a tuple twice: never a grouping's, the walker decides
			}
			s = int((u64(s) + 1) & p.mask)
		}
		for q in 0 .. nk {
			p.keys[s * nk + q] = parts[q]
		}
		p.slot[s] = i + 1
	}
	// the entries' flags: a compound key's, no propagated bit (the values are scalars)
	flags := cx.entries_flags([cx.mk_entry_compound('(0, 0)', cx.mk_int(0))])
	mv := cx.mk_lazy_map(n, flags, FaTupleKV{
		nk:   nk
		keys: keys
		ints: ints
		flts: flts
		flt:  !isint
	})
	fl_pre_put(mv, p)
	return mv
}
