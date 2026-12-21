@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_pres_kept.v — cx-core-code#309 (cx pivots TPC-H q04's $late, cx build --native): a
// [?to-map] of a grouping by one int key whose pairs are ($key, LITERAL), with [where]s before the
// group-by,
//
//   [= $late [?to-map [?for [in $l $li] [where [< $l.l_commitdate $l.l_receiptdate]]
//                       [group-by $l.l_orderkey] [yield ($key, true)]]]]
//
// is a presence map of the kept rows' distinct keys. fl_agg_filtered listed every kept row
// (fs_kept_rows_cmp: 3.8 of q04's 6 million lineitem rows), gathered their keys into a list of
// their own (fj_gather_on) and grouped that list by the keys' offsets (fa_dense_groups_par) before
// fa_pres_to_map: at SF1 on box-p (cell box-p-cea29, 1 ms samples) fs_kept_range 43,
// fj_gather_chunks 24 and fa_dense_mark 16 of the workers' ms. When the kept rows' keys arrive in
// non-decreasing order (lineitem by l_orderkey) the groups in first-appearance order are the
// distinct keys in that order, so each worker reads its chunks' kept rows (fs_keep_chunk, the
// selection's own kernels) and keeps each key that differs from the one before; the ranges joined
// in chunk order, a range's first key dropped when it is the last of the range before, are the
// map's keys (fa_pres_map_of). A kept key below the one before — in a range or across two — and
// the passes above answer, as before.

// g_fs_pres_kept counts the maps made so (fused_pres_kept_test.v). fs_pres_kept_env_off
// (CX_FUSED_PRES_KEPT=0) and g_fs_pres_kept_off (a test's): the passes above, as before (a
// measurement reads both).
__global g_fs_pres_kept = u64(0)
__global g_fs_pres_kept_off = false

const fs_pres_kept_env_off = os.getenv('CX_FUSED_PRES_KEPT') == '0'

// cx-core-code#309 piece 96 (pres_direct): a range appended each distinct kept key (`keys << v`,
// the array grown by doubling: array_push 275 and its copies 99 of the workers' ~1,000 samples in
// q04 x20, cell box-1-cea43) and the caller joined the ranges' keys, a copy of every key onto fresh
// memory on its own thread (28 of its 170). A range now makes room for a chunk's kept rows — from
// its second chunk on for the keys its rest would hold at the rate met so far, an eighth over —
// and writes the keys in place, the length set once a chunk; the ranges' keys are copied to their
// places on the workers, a range a worker, into an array that is not zero-filled.
// g_fs_pres_direct counts the ranges that wrote in place, g_fs_pres_joined the joins on the
// workers (fused_pres_direct_test.v). fs_pres_direct_env_off (CX_FUSED_PRES_DIRECT=0) and
// g_fs_pres_direct_off (a test's): appended and joined on the caller, as before (a measurement
// reads both). fs_pres_join_min — fewer keys are joined on the caller.
__global g_fs_pres_direct = u64(0)
__global g_fs_pres_joined = u64(0)
__global g_fs_pres_direct_off = false

const fs_pres_direct_env_off = os.getenv('CX_FUSED_PRES_DIRECT') == '0'
const fs_pres_join_min = 16384

// FsPres is one worker's distinct kept keys over its chunks, in row order, and its kept rows; or a
// bail (a key column the kernels do not read, a [where] the walker decides, a key out of order).
struct FsPres {
	bail bool
	keys []i64
	kept int
}

// fs_pres_range reads the kept rows of chunks [c_lo, c_hi) of `l` (the [where]s of `p`, the
// comparisons `cmps`) and their int key field `f`.
@[direct_array_access]
fn fs_pres_range(l &cx.ShapedRecordList, p &SfPlan, cmps []FlCmp, f int, c_lo int, c_hi int) FsPres {
	mut keys := []i64{}
	mut sel := []int{}
	lead := fcr_lead(cmps)
	mut rks := []&FcrRank{cap: lead}
	for _ in 0 .. lead {
		rks << &FcrRank{}
	}
	mut sftabs := sf_tabs_of()
	mut kept := 0
	mut last := i64(0)
	mut have := false
	direct := !fs_pres_direct_env_off && !g_fs_pres_direct_off
	// the range's rows, and those of its chunks read so far (the keys' room, below)
	mut total := 0
	for ci in c_lo .. c_hi {
		total += l.chunks[ci].rows
	}
	mut seen := 0
	defer {
		if direct && seen > 0 {
			stdatomic.add_u64(&g_fs_pres_direct, 1)
		}
	}
	for ci in c_lo .. c_hi {
		ch := l.chunks[ci]
		if ch.rows == 0 {
			continue
		}
		c := ch.col(f)
		if c.kind() != .integer || c.scalar_type() != .int_type || !c.all_valid() {
			return FsPres{
				bail: true
			}
		}
		if sel.len < ch.rows {
			sel = []int{len: ch.rows}
		}
		ps := unsafe { &int(sel.data) }
		n := fs_keep_chunk(ch, p, cmps, ps, rks, mut sftabs)
		if n < 0 {
			return FsPres{
				bail: true
			}
		}
		kept += n
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		if direct {
			// room for a key a kept row, the keys written in place and the length set once
			if keys.cap - keys.len < n {
				mut want := keys.len + n
				if seen > 0 && keys.len > 0 {
					est := int(i64(keys.len) * i64(total) / i64(seen))
					if est + est / 8 > want {
						want = est + est / 8
					}
				}
				keys.ensure_cap(want)
			}
			mut m := 0
			unsafe {
				pk := &i64(keys.data) + keys.len
				for k in 0 .. n {
					i := ps[k]
					v := if w == 8 {
						p8[i]
					} else if w == 4 {
						i64(p4[i])
					} else {
						c.int_value(i)
					}
					if have {
						if v == last {
							continue
						}
						if v < last {
							return FsPres{
								bail: true
							}
						}
					}
					pk[m] = v
					m++
					last = v
					have = true
				}
				keys.len += m
			}
			seen += ch.rows
			continue
		}
		for k in 0 .. n {
			i := unsafe { ps[k] }
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			if have {
				if v == last {
					continue
				}
				if v < last {
					return FsPres{
						bail: true
					}
				}
			}
			keys << v
			last = v
			have = true
		}
	}
	return FsPres{
		keys: keys
		kept: kept
	}
}

// fl_pres_kept answers fl_agg_filtered's comprehension `f` over `l` (plan `p`, aggregate plan
// `fp`) as the presence map of its kept rows' distinct keys, or none when it is not a [?to-map]'s
// one source with pairs ($key, LITERAL) of a one-part int key and nothing after the group-by, when
// a range bails or its kept keys are out of order, or when too few rows are kept for a fused pass.
fn fl_pres_kept(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, fp &FaPlan) ?cx.Node {
	if fs_pres_kept_env_off || g_fs_pres_kept_off {
		return none
	}
	if fp.seqo.len != 2 || fp.seqo[0] < 0 || fp.seqo[1] >= 0 || fp.seqlit.len < 2 || fp.tuple
		|| fp.tmap || fp.isstr || fp.parts.len != 1 || fp.kdict[0] || fp.ktext[0]
		|| fp.order.len > 0 || fp.limit >= 0 || fp.having.len > 0 || isnil(g_fa_map_comp)
		|| g_fa_map_comp != voidptr(f.clauses.data) || f.outer_form != .sequence
		|| f.path.len != 0 {
		return none
	}
	mut k0 := fp.seqo[0]
	for fp.outs[k0].op == .alias {
		k0 = fp.outs[k0].a
	}
	if fp.outs[k0].op != .key {
		return none
	}
	lit := fp.seqlit[1]
	if !lit.is_scalar_node()
		|| lit.scalar_kind() !in [.int_type, .float_type, .bool_type, .string_type] {
		return none
	}
	nch := l.chunks.len
	if nch == 0 {
		return none
	}
	kf := fp.parts[0]
	nw := fused_workers(nch)
	mut parts := []FsPres{}
	if nw <= 1 {
		parts << fs_pres_range(l, &p.sf, p.cmps, kf, 0, nch)
	} else {
		// piece 78 (pool): the kept workers (fused_pool.v)
		parts = []FsPres{len: nw}
		ppp := unsafe { &FsPres(parts.data) }
		sfp := &p.sf
		cmps := p.cmps
		fw_run(nw, fn [l, sfp, cmps, kf, nch, nw, ppp] (w int) {
			unsafe {
				ppp[w] = fs_pres_range(l, sfp, cmps, kf, nch * w / nw, nch * (w + 1) / nw)
			}
		})
	}
	mut n := 0
	mut kept := 0
	for pt in parts {
		if pt.bail {
			return none
		}
		n += pt.keys.len
		kept += pt.kept
	}
	if kept < fused_min_rows {
		return none
	}
	mut keys := []i64{}
	mut joined := false
	// cx-core-code#309 piece 139: the parts kept, the dense table filled on the workers
	if parts.len > 1 && n >= fs_pres_join_min && !fs_pres_parts_env_off && !g_fs_pres_parts_off {
		if mv := fs_pres_parts_map(parts, lit) {
			g_fa_map_comp = unsafe { nil }
			g_fa_map_done = true
			g_fa_map_runs++
			g_fa_pres_maps++
			g_fused_runs++
			g_fused_agg_runs++
			g_fs_pres_kept++
			return mv
		}
	}
	// piece 96 (pres_direct): the ranges' keys copied to their places on the workers
	if parts.len > 1 && n >= fs_pres_join_min && !fs_pres_direct_env_off && !g_fs_pres_direct_off {
		mut offs := []int{len: parts.len}
		mut froms := []int{len: parts.len}
		mut tot := 0
		mut hv := false
		mut lk := i64(0)
		for pi, pt in parts {
			offs[pi] = tot
			if pt.keys.len == 0 {
				continue
			}
			if hv {
				if pt.keys[0] < lk {
					return none
				}
				if pt.keys[0] == lk {
					froms[pi] = 1
				}
			}
			tot += pt.keys.len - froms[pi]
			lk = pt.keys[pt.keys.len - 1]
			hv = true
		}
		if tot == 0 {
			return none
		}
		keys = fa_unfilled[i64](tot)
		pd := unsafe { &i64(keys.data) }
		ppp := unsafe { &FsPres(parts.data) }
		fw_run(parts.len, fn [ppp, offs, froms, pd] (pi int) {
			unsafe {
				pt := &ppp[pi]
				m := pt.keys.len - froms[pi]
				if m > 0 {
					vmemcpy(pd + offs[pi], &i64(pt.keys.data) + froms[pi], m * int(sizeof(i64)))
				}
			}
		})
		g_fs_pres_joined++
		joined = true
	} else {
		keys = []i64{cap: n}
	}
	mut have := false
	mut last := i64(0)
	for pt in parts {
		if joined {
			break
		}
		if pt.keys.len == 0 {
			continue
		}
		mut from := 0
		if have {
			if pt.keys[0] < last {
				return none
			}
			if pt.keys[0] == last {
				from = 1
			}
		}
		keys << pt.keys[from..]
		last = pt.keys[pt.keys.len - 1]
		have = true
	}
	if keys.len == 0 {
		return none
	}
	mv := fa_pres_map_of(keys, keys[0], keys[keys.len - 1], lit)
	g_fa_map_comp = unsafe { nil }
	g_fa_map_done = true
	g_fa_map_runs++
	g_fa_pres_maps++
	g_fused_runs++
	g_fused_agg_runs++
	g_fs_pres_kept++
	return mv
}

// cx-core-code#309 piece 139 (pres_parts): TPC-H q04's $late — the distinct orders a late line
// keeps, ~1.4 million keys in row order over the workers' ranges — was one list made by copying
// every range's keys into fresh pages (piece 96: memmove 166 of q04's working samples, box-1
// prof-cea66) and a byte a key set on the caller (fa_pres_map_of), for a map the query only probes.
// fs_pres_parts_map keeps the ranges' lists as they are, sets each range's keys' bytes of the
// dense table on its worker, and gives the map entries that are the lists joined only when read
// (FaPresParts) — the same keys in the same order. A span past the dense table's: none (the join).

// g_fs_pres_parts counts the presence maps made so (fused_pres_parts_test.v).
// fs_pres_parts_env_off (CX_FUSED_PRES_PARTS=0) and g_fs_pres_parts_off (a test's): the keys joined,
// as before.
__global g_fs_pres_parts = u64(0)
__global g_fs_pres_parts_off = false

const fs_pres_parts_env_off = os.getenv('CX_FUSED_PRES_PARTS') == '0'

// fs_pres_parts_map is the presence map of the ranges' keys `parts` (each distinct and ascending;
// a range's first key may be the one before it's last), every value `lit`, or none: a key out of
// order across ranges, no key, or a span the dense table does not take.
fn fs_pres_parts_map(parts []FsPres, lit cx.Node) ?cx.Node {
	mut froms := []int{len: parts.len}
	mut tot := 0
	mut hv := false
	mut lo := i64(0)
	mut hi := i64(0)
	for pi, pt in parts {
		if pt.keys.len == 0 {
			continue
		}
		if hv {
			if pt.keys[0] < hi {
				return none
			}
			if pt.keys[0] == hi {
				froms[pi] = 1
			}
		} else {
			lo = pt.keys[0]
		}
		tot += pt.keys.len - froms[pi]
		hi = pt.keys[pt.keys.len - 1]
		hv = true
	}
	if tot == 0 || u64(hi) - u64(lo) >= sp_dense_span(tot) {
		return none
	}
	mut d := []u8{len: int(u64(hi) - u64(lo)) + 1}
	pd := unsafe { &u8(d.data) }
	ppp := unsafe { &FsPres(parts.data) }
	fw_run(parts.len, fn [ppp, froms, pd, lo] (pi int) {
		unsafe {
			pt := &ppp[pi]
			pk := &i64(pt.keys.data)
			for k in froms[pi] .. pt.keys.len {
				pd[u64(pk[k]) - u64(lo)] = 1
			}
		}
	})
	mut lists := [][]i64{cap: parts.len}
	mut starts := []int{cap: parts.len}
	for pi, pt in parts {
		if pt.keys.len - froms[pi] > 0 {
			lists << pt.keys
			starts << froms[pi]
		}
	}
	g_fs_pres_parts++
	return fa_pres_map_dense(lists, starts, tot, d, lo, lit)
}
