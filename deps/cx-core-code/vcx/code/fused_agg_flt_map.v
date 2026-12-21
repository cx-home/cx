@[has_globals]
module code

import cx
import os

// fused_agg_flt_map.v — cx-core-code#309: a [?to-map] of a grouping by one int field whose pairs
// are ($key, a float the kernels fold) — TPC-H q02's $least ([$min $group/c] of a float cost),
// q18's $big ([$sum $group/q]) — is answered as fa_int_to_map answers an int fold: a lazy map with
// the lookup table fl_lookup_table would make of its entries kept beside it (fl_pre_put; a float
// table: FlLookup.flt, the values in `flts`). A later kernel's [$map:get M K] or [$present …] reads
// the table; the entries (an int key, the float's node — fa_node_at's) and the map's own index are
// made only when another read needs them. The eager path built a key node and a float node a
// group, pushed each entry, built the index, and the next kernel read them all back into a table
// (q02 at SF1 on box-p, cell box-p-cea24: 5 of its 10 ms on the caller).

// g_fa_flt_maps counts the maps fa_flt_to_map answered (fused_flt_map_test.v). fa_flt_map_env_off
// (CX_FUSED_FLT_MAP=0) and g_fa_flt_map_off (a test's): the eager map, as before (a measurement
// reads both).
__global g_fa_flt_maps = u64(0)
__global g_fa_flt_map_off = false

const fa_flt_map_env_off = os.getenv('CX_FUSED_FLT_MAP') == '0'

// FaKVF is the source of the lazy map fa_flt_to_map answers: the groups' int keys in the answer's
// order and each one's float, as the eager path makes the entries when a read first needs them.
struct FaKVF {
	keys []i64
	vals []f64
}

fn (z FaKVF) lazy_entries() []cx.MapEntry {
	mut es := []cx.MapEntry{cap: z.keys.len}
	for i, k in z.keys {
		es << cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(k)
			value:     cx.mk_float(z.vals[i])
		}
	}
	return es
}

// fa_out_flt_fold: output oi (no alias) is a float sum, max or min the kernels folded into its
// answer for every group, none of them null.
fn fa_out_flt_fold(fp &FaPlan, g &FaGroups, answers []&FaAnswer, oi int) bool {
	o := fp.outs[oi]
	if o.op !in [.sum, .max, .min] || !fp.flt[o.col] || isnil(answers[oi]) {
		return false
	}
	return answers[oi].flts.len == g.n && answers[oi].nul.len == 0
}

// fa_flt_to_map is fa_int_to_map for X a float fold (fa_out_flt_fold): the groups in order `ord`
// as a lazy map with a float lookup table — one slot a key, its value the group's float. none —
// a key column that is no int column, a key twice — and the eager path answers.
@[direct_array_access]
fn fa_flt_to_map(l &cx.ShapedRecordList, fp &FaPlan, g &FaGroups, answers []&FaAnswer, xo int, ord []int) ?cx.Node {
	n := ord.len
	if n == 0 || fa_flt_map_env_off || g_fa_flt_map_off || !fa_out_flt_fold(fp, g, answers, xo) {
		return none
	}
	// every group of the answer is one of the groups (the cells below are read with no bounds check)
	for gi in ord {
		if gi < 0 || gi >= g.n {
			return none
		}
	}
	// each group's key: the dense pass's, else its part's int cell at the group's first row
	mut gk := []i64{}
	if g.dkeys.len == g.n {
		gk = unsafe { g.dkeys }
	} else {
		gk = []i64{len: g.n}
		for lo := 0; lo < g.n; lo += cx.chunk_rows_max {
			hi := if lo + cx.chunk_rows_max < g.n { lo + cx.chunk_rows_max } else { g.n }
			col := l.gather_field(fp.parts[0], g.first[lo..hi]) or { return none }
			if col.kind() != .integer || col.scalar_type() != .int_type || !col.all_valid() {
				return none
			}
			for i in 0 .. hi - lo {
				gk[lo + i] = col.int_value(i)
			}
		}
	}
	// the answer's keys and floats in its order (the map owns both: the lazy source reads them)
	src := unsafe { &f64(answers[xo].flts.data) }
	mut keys := []i64{len: n}
	mut vals := []f64{len: n}
	for i, gi in ord {
		keys[i] = gk[gi]
		vals[i] = unsafe { src[gi] }
	}
	flags := cx.entries_flags([
		cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(keys[0])
			value:     cx.mk_float(vals[0])
		},
	])
	// keys that lie close together: a table of one cell a key value in [min, max] (fa_int_to_map's)
	mut kmin := keys[0]
	mut kmax := keys[0]
	for k in keys {
		kmin = if k < kmin { k } else { kmin }
		kmax = if k > kmax { k } else { kmax }
	}
	span := u64(kmax) - u64(kmin)
	if !fa_direct_map_off && span < u64(fa_direct_map_span) * u64(n) + 1024 {
		mut dp := &FlLookup{
			nk:   1
			flt:  true
			dir:  true
			dmin: kmin
			slot: []int{len: int(span) + 1}
			flts: vals
			full: true
		}
		dps := unsafe { &int(dp.slot.data) }
		for i in 0 .. n {
			d := int(u64(keys[i]) - u64(kmin))
			unsafe {
				if dps[d] != 0 {
					return none // a key twice: never a grouping's, the eager path decides
				}
				dps[d] = i + 1
			}
		}
		dmv := cx.mk_lazy_map(n, flags, FaKVF{
			keys: keys
			vals: vals
		})
		fl_pre_put(dmv, dp)
		g_fa_flt_maps++
		return dmv
	}
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut p := &FlLookup{
		nk:   1
		flt:  true
		mask: u64(size - 1)
		keys: []i64{len: size}
		slot: []int{len: size}
		flts: vals
		full: true
	}
	pk := unsafe { &i64(p.keys.data) }
	ps := unsafe { &int(p.slot.data) }
	for i in 0 .. n {
		k := keys[i]
		mut s := int(fm_hash(k) & p.mask)
		unsafe {
			for ps[s] != 0 {
				if pk[s] == k {
					return none // a key twice: never a grouping's, the eager path decides
				}
				s = int((u64(s) + 1) & p.mask)
			}
			pk[s] = k
			ps[s] = i + 1
		}
	}
	mv := cx.mk_lazy_map(n, flags, FaKVF{
		keys: keys
		vals: vals
	})
	fl_pre_put(mv, p)
	g_fa_flt_maps++
	return mv
}
