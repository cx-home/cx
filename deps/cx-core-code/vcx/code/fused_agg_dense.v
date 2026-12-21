@[has_globals]
module code

import cx
import os

// fused_agg_dense.v — a grouping by one int field that folds nothing, its keys in a narrow range
// (cx-core-code#163, TPC-H q22's $buyers: [?to-map [?for [in $o $orders] [group-by $o.o_custkey]
// [yield ($key, true)]]], 100k keys in 1..150000 over 1.5 million orders).
//
// Its groups are found in one walk over the rows: a row's group is read from an array indexed by
// its key's offset from the least key (-1: none yet, so the row opens a group). The groups come out
// in first-appearance order with their counts, as the partitioned pass (fused_agg_part.v) answers
// them after a hash, a partition list, a per-partition table and a rank pass; nothing else of
// FaGroups is read when no column is folded.

// fa_dense_span_max — the most offsets a dense grouping's array holds (64 MB of ints); the span
// must also be at most twice the rows (plus fa_dense_span_pad), so a few keys far apart decline
const fa_dense_span_max = 1 << 24
const fa_dense_span_pad = 4096

// fa_dense_ok reports whether the plan's grouping can be grouped by offset: one int key part (not
// text, not packed), no column folded, every output the key, its part, its cast or the count, and
// no row filter, lookup, join, [where] after the group-by or binding after it.
// FaPres is the source of the lazy map fa_pres_to_map answers: the groups' int keys in order, each
// entry's value the one literal, as the eager path makes them when a read first needs the entries.
struct FaPres {
	keys []i64
	lit  cx.Node
}

fn (z FaPres) lazy_entries() []cx.MapEntry {
	mut es := []cx.MapEntry{cap: z.keys.len}
	for k in z.keys {
		es << cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(k)
			value:     z.lit
		}
	}
	return es
}

// g_fa_pres_idents counts the presence maps whose keys are the groups' own array
// (fused_map_ident_test.v). fa_pres_ident_off (CX_FUSED_MAP_IDENT=0) and g_fa_pres_ident_off (a
// test's): the keys are copied in the answer's order, as before (cx-core-code#309; a measurement
// reads both).
__global g_fa_pres_idents = u64(0)
__global g_fa_pres_ident_off = false

const fa_pres_ident_off = os.getenv('CX_FUSED_MAP_IDENT') == '0'

// fa_pres_to_map answers the map [?to-map] builds of a dense grouping's pairs ($key, LITERAL), the
// groups in order `ord` and their keys `dkeys` distinct, as a lazy map with a presence-only lookup
// probe kept beside it (fl_pre_put: FlLookup.pres with its SfProbe, read only by a [where [$present
// [$map:get M K]]], sp_probe_of), or none for a
// literal that is no int, float, bool or text scalar (the eager path decides those).
@[direct_array_access]
fn fa_pres_to_map(dkeys []i64, ord []int, lit cx.Node) ?cx.Node {
	if !lit.is_scalar_node()
		|| lit.scalar_kind() !in [.int_type, .float_type, .bool_type, .string_type] {
		return none
	}
	n := ord.len
	if n == 0 {
		return none
	}
	for gi in ord {
		if gi < 0 || gi >= dkeys.len {
			return none
		}
	}
	// cx-core-code#309 (q04, q22): the answer in the groups' own order — no [order-by], [limit] or
	// [where] after the grouping reordered or dropped one — takes the groups' keys as they are
	// (fa_int_to_map's `ident`); the array is not written after this
	mut ident := !fa_pres_ident_off && !g_fa_pres_ident_off && dkeys.len == n
	if ident {
		for i in 0 .. n {
			if ord[i] != i {
				ident = false
				break
			}
		}
	}
	mut keys := []i64{}
	mut lo := dkeys[ord[0]]
	mut hi := lo
	if ident {
		keys = unsafe { dkeys }
		for k in keys {
			lo = if k < lo { k } else { lo }
			hi = if k > hi { k } else { hi }
		}
		g_fa_pres_idents++
	} else {
		keys = []i64{len: n}
		for i in 0 .. n {
			k := dkeys[ord[i]]
			keys[i] = k
			lo = if k < lo { k } else { lo }
			hi = if k > hi { k } else { hi }
		}
	}
	return fa_pres_map_of(keys, lo, hi, lit)
}

// fa_pres_map_of is fa_pres_to_map's map of `keys` — distinct, in the answer's order, the least
// `lo` and the greatest `hi` — each read present as `lit` (a scalar fa_pres_to_map accepts).
@[direct_array_access]
fn fa_pres_map_of(keys []i64, lo i64, hi i64, lit cx.Node) cx.Node {
	n := keys.len
	// every entry's value reads present (a scalar, no absence): a key's state is 1 (sp_state_of)
	mut sp := &SfProbe{}
	if u64(hi) - u64(lo) < sp_dense_span(n) {
		mut d := []u8{len: int(u64(hi) - u64(lo)) + 1}
		for k in keys {
			d[int(u64(k) - u64(lo))] = 1
		}
		sp.dense = d
		sp.dmin = lo
		g_sp_dense_probes++
	} else {
		mut size := 16
		for size < 2 * n {
			size *= 2
		}
		sp.mask = u64(size - 1)
		sp.ints = []i64{len: size}
		sp.used = []u8{len: size}
		for k in keys {
			mut s := int(fm_hash(k) & sp.mask)
			for sp.used[s] != 0 {
				s = int((u64(s) + 1) & sp.mask)
			}
			sp.ints[s] = k
			sp.used[s] = 1
		}
		// cx-core-code#309 piece 109: a bit a key value beside the hash when the range allows it
		sp_make_bits(mut sp, n, lo, hi)
	}
	p := &FlLookup{
		pres: true
		sp:   sp
	}
	flags := cx.entries_flags([
		cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(keys[0])
			value:     lit
		},
	])
	mv := cx.mk_lazy_map(n, flags, FaPres{
		keys: keys
		lit:  lit
	})
	fl_pre_put(mv, p)
	return mv
}

// FaPresParts is the source of a presence map whose keys stay the ranges' lists (piece 139,
// fs_pres_parts_map): lists[i][starts[i]..] in order are the keys, each read present as `lit`.
struct FaPresParts {
	lists  [][]i64
	starts []int
	lit    cx.Node
}

fn (z FaPresParts) lazy_entries() []cx.MapEntry {
	mut n := 0
	for i, l in z.lists {
		n += l.len - z.starts[i]
	}
	mut es := []cx.MapEntry{cap: n}
	for i, l in z.lists {
		for k in l[z.starts[i]..] {
			es << cx.MapEntry{
				key_type:  .int_type
				key_value: cx.sv_of(k)
				value:     z.lit
			}
		}
	}
	return es
}

// fa_pres_map_dense is fa_pres_map_of's map of the `n` keys lists[i][starts[i]..] (distinct, in
// order) with its dense table `d` from `lo` already made (one byte a key value, 1 for a key held).
fn fa_pres_map_dense(lists [][]i64, starts []int, n int, d []u8, lo i64, lit cx.Node) cx.Node {
	mut sp := &SfProbe{}
	sp.dense = d
	sp.dmin = lo
	g_sp_dense_probes++
	p := &FlLookup{
		pres: true
		sp:   sp
	}
	flags := cx.entries_flags([
		cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(lists[0][starts[0]])
			value:     lit
		},
	])
	mv := cx.mk_lazy_map(n, flags, FaPresParts{
		lists:  lists
		starts: starts
		lit:    lit
	})
	fl_pre_put(mv, p)
	return mv
}

fn fa_dense_ok(p &FlPlan, fp &FaPlan) bool {
	if fp.parts.len != 1 || fp.ktext[0] || fp.kdict[0] || fp.pack || fp.cols.len != 0
		|| fp.having.len != 0 {
		return false
	}
	if p.where_at.len != 0 || p.cmps.len != 0 || p.joins.len != 0 || p.lookups {
		return false
	}
	for o in fp.outs {
		if o.op !in [.key, .nth, .kcast, .count, .alias] {
			return false
		}
	}
	return true
}

// fa_dense_groups answers the groups of fp's one int key over l's rows by offset, or none when the
// keys' span is too wide (fa_dense_span_max, twice the rows).
fn fa_dense_groups(l &cx.ShapedRecordList, fp &FaPlan) ?FaGroups {
	f := fp.parts[0]
	// more than two chunks and more than one worker: grouped on the workers (cx-core-code#309)
	nw := fused_workers(l.chunks.len)
	if nw > 1 && l.chunks.len > 2 && !fa_dense_par_off {
		return fa_dense_groups_par(l, f, nw)
	}
	mut mn := i64(max_i64)
	mut mx := i64(min_i64)
	mut total := 0
	for ch in l.chunks {
		c := ch.col(f)
		w := c.width()
		if w == 8 {
			pv := unsafe { &i64(c.values_ptr()) }
			for i in 0 .. ch.rows {
				v := unsafe { pv[i] }
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		} else if w == 4 {
			pv := unsafe { &i32(c.values_ptr()) }
			for i in 0 .. ch.rows {
				v := i64(unsafe { pv[i] })
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		} else {
			for i in 0 .. ch.rows {
				v := c.int_value(i)
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		}
		total += ch.rows
	}
	if total == 0 {
		return none
	}
	d := mx - mn
	if d < 0 || d >= i64(fa_dense_span_max) || d >= i64(2) * i64(total) + i64(fa_dense_span_pad) {
		return none
	}
	mut gid := []int{len: int(d) + 1, init: -1}
	ng := if total < int(d) + 1 { total } else { int(d) + 1 }
	mut first := []int{len: ng}
	mut counts := []int{len: ng}
	mut dkeys := []i64{len: ng}
	pg := unsafe { &int(gid.data) }
	pf := unsafe { &int(first.data) }
	pc := unsafe { &int(counts.data) }
	pk := unsafe { &i64(dkeys.data) }
	mut n := 0
	mut row := 0
	for ch in l.chunks {
		c := ch.col(f)
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		for i in 0 .. ch.rows {
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			x := int(v - mn)
			gi := unsafe { pg[x] }
			if gi < 0 {
				unsafe {
					pg[x] = n
					pf[n] = row + i
					pc[n] = 1
					pk[n] = v
				}
				n++
			} else {
				unsafe {
					pc[gi]++
				}
			}
		}
		row += ch.rows
	}
	return FaGroups{
		n:      n
		first:  first[..n]
		counts: counts[..n]
		dkeys:  dkeys[..n]
	}
}

// fa_dense_par_off (CX_FUSED_DENSE_PAR=0): a dense grouping is walked on one thread whatever its
// rows (cx-core-code#309's workers' pass off; a measurement reads both)
const fa_dense_par_off = os.getenv('CX_FUSED_DENSE_PAR') == '0'

// fa_dense_minmax writes the least and greatest key of each chunk of c_lo .. c_hi into pmn and pmx
// (an empty chunk: max_i64 and min_i64); it answers the chunks read.
fn fa_dense_minmax(l &cx.ShapedRecordList, f int, c_lo int, c_hi int, pmn &i64, pmx &i64) int {
	for k in c_lo .. c_hi {
		ch := l.chunks[k]
		c := ch.col(f)
		w := c.width()
		mut mn := i64(max_i64)
		mut mx := i64(min_i64)
		if w == 8 {
			pv := unsafe { &i64(c.values_ptr()) }
			for i in 0 .. ch.rows {
				v := unsafe { pv[i] }
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		} else if w == 4 {
			pv := unsafe { &i32(c.values_ptr()) }
			for i in 0 .. ch.rows {
				v := i64(unsafe { pv[i] })
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		} else {
			for i in 0 .. ch.rows {
				v := c.int_value(i)
				mn = if v < mn { v } else { mn }
				mx = if v > mx { v } else { mx }
			}
		}
		unsafe {
			pmn[k] = mn
			pmx[k] = mx
		}
	}
	return c_hi - c_lo
}

// FaDenseMarks is one worker's marks: the keys it met first (n) and, per chunk, how many of them
// have their first row in that chunk.
struct FaDenseMarks {
	n   int
	per []int
}

// fa_dense_mark marks the keys of the offsets x_lo .. x_hi (a key's offset is the key less mn):
// over every row in order, a row whose key lies in the range counts in pcn at the key's offset,
// and the first such row is written to pfr there. Only this worker reads or writes those offsets.
// A chunk whose keys (cmn, cmx: fa_dense_minmax) all lie outside the range is not read.
fn fa_dense_mark(l &cx.ShapedRecordList, f int, mn i64, x_lo int, x_hi int, pfr &int, pcn &int, cmn []i64, cmx []i64) FaDenseMarks {
	span := u64(x_hi - x_lo)
	k_lo := mn + i64(x_lo)
	k_hi := mn + i64(x_hi)
	mut per := []int{len: l.chunks.len}
	mut n := 0
	mut row := 0
	for k, ch in l.chunks {
		if ch.rows == 0 || cmx[k] < k_lo || cmn[k] >= k_hi {
			row += ch.rows
			continue
		}
		c := ch.col(f)
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		mut met := 0
		for i in 0 .. ch.rows {
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			x := int(v - mn)
			if u64(x - x_lo) < span {
				unsafe {
					if pcn[x] == 0 {
						pfr[x] = row + i
						met++
					}
					pcn[x]++
				}
			}
		}
		per[k] = met
		n += met
		row += ch.rows
	}
	return FaDenseMarks{
		n:   n
		per: per
	}
}

// fa_dense_fill numbers the groups whose first row lies in the chunks c_lo .. c_hi (rows from
// row0), from group g0 in row order: a row that is its key's first row (pfr) opens the next group
// — its first row, its count (pcn) and its key written to pf, pc and pk. It answers the group
// after its last.
fn fa_dense_fill(l &cx.ShapedRecordList, f int, mn i64, pfr &int, pcn &int, c_lo int, c_hi int, row0 int, g0 int, pf &int, pc &int, pk &i64) int {
	mut g := g0
	mut row := row0
	for k in c_lo .. c_hi {
		ch := l.chunks[k]
		c := ch.col(f)
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		for i in 0 .. ch.rows {
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			x := int(v - mn)
			unsafe {
				if pfr[x] == row + i {
					pf[g] = row + i
					pc[g] = pcn[x]
					pk[g] = v
					g++
				}
			}
		}
		row += ch.rows
	}
	return g
}

// g_fa_dense_scatter counts the workers' dense groupings whose keys were marked from one read of
// the rows (piece 118, fused_dense_scatter_test.v). fa_dense_scatter_env_off
// (CX_FUSED_DENSE_SCATTER=0) and g_fa_dense_scatter_off (a test's): every range's worker reads the
// chunks that reach it, as before (a measurement reads both).
__global g_fa_dense_scatter = u64(0)
__global g_fa_dense_scatter_off = false

const fa_dense_scatter_env_off = os.getenv('CX_FUSED_DENSE_SCATTER') == '0'

// FaDenseScat is one worker's rows by the range that owns each row's key offset: range b's rows
// are [off[b], off[b + 1]) of `kr`, in row order, each (offset << 32) | row.
struct FaDenseScat {
mut:
	off []int
	kr  []u64
}

// fa_dense_scatter_rows reads the chunks c_lo .. c_hi (rows from row0) once and answers their rows
// by range: a key offset x belongs to range (x * mult) >> 32, mult = (nw << 32) / span, so the
// ranges are nw runs of consecutive offsets.
@[direct_array_access]
fn fa_dense_scatter_rows(l &cx.ShapedRecordList, f int, mn i64, mult u64, nw int, c_lo int, c_hi int, row0 int) FaDenseScat {
	mut off := []int{len: nw + 1}
	mut n := 0
	for k in c_lo .. c_hi {
		ch := l.chunks[k]
		if ch.rows == 0 {
			continue
		}
		c := ch.col(f)
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		for i in 0 .. ch.rows {
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			b := int((u64(v - mn) * mult) >> 32)
			unsafe {
				off[b + 1]++
			}
		}
		n += ch.rows
	}
	mut at := []int{len: nw}
	for b in 0 .. nw {
		off[b + 1] += off[b]
		at[b] = off[b]
	}
	mut kr := fa_unfilled[u64](n)
	pkr := unsafe { &u64(kr.data) }
	pat := unsafe { &int(at.data) }
	mut row := row0
	for k in c_lo .. c_hi {
		ch := l.chunks[k]
		if ch.rows == 0 {
			continue
		}
		c := ch.col(f)
		w := c.width()
		p8 := unsafe { &i64(c.values_ptr()) }
		p4 := unsafe { &i32(c.values_ptr()) }
		for i in 0 .. ch.rows {
			v := if w == 8 {
				unsafe { p8[i] }
			} else if w == 4 {
				i64(unsafe { p4[i] })
			} else {
				c.int_value(i)
			}
			x := u64(v - mn)
			b := int((x * mult) >> 32)
			unsafe {
				pkr[pat[b]] = (x << 32) | u64(u32(row + i))
				pat[b]++
			}
		}
		row += ch.rows
	}
	return FaDenseScat{
		off: off
		kr:  kr
	}
}

// fa_dense_scatter_mark marks range b's key offsets from the workers' rows of that range, the
// workers in chunk order and each one's rows in row order — every row of the range in row order,
// as fa_dense_mark meets them: a key's first row to pfr and its count to pcn at its offset, and
// per chunk how many keys have their first row there (cw[w]: worker w's first chunk).
@[direct_array_access]
fn fa_dense_scatter_mark(sc []FaDenseScat, b int, pfr &int, pcn &int, rows0 []int, cw []int) FaDenseMarks {
	nch := rows0.len - 1
	mut per := []int{len: nch}
	mut n := 0
	for w, s in sc {
		mut k := cw[w]
		pkr := unsafe { &u64(s.kr.data) }
		for j in s.off[b] .. s.off[b + 1] {
			unsafe {
				e := pkr[j]
				x := int(e >> 32)
				if pcn[x] == 0 {
					row := int(u32(e))
					pfr[x] = row
					for row >= rows0[k + 1] {
						k++
					}
					per[k]++
					n++
				}
				pcn[x]++
			}
		}
	}
	return FaDenseMarks{
		n:   n
		per: per
	}
}

// fa_dense_scatter_marks is the marks of fa_dense_groups_par for keys spread over every chunk
// (piece 118; TPC-H q22's $buyers: 1.5 million orders' customer keys, every chunk reaching every
// range, so each of the nw workers read every row): two passes on the kept workers — each worker
// reads its own chunks once and files every row under the range that owns its key's offset
// (fa_dense_scatter_rows), then each range's worker marks its offsets from the rows filed under
// it, in row order (fa_dense_scatter_mark). No offset has two writers; pfr, pcn and the firsts a
// chunk are fa_dense_mark's.
fn fa_dense_scatter_marks(l &cx.ShapedRecordList, f int, mn i64, span int, nw int, pfr &int, pcn &int, rows0 []int) []FaDenseMarks {
	nch := l.chunks.len
	mult := (u64(nw) << 32) / u64(span)
	mut cw := []int{len: nw}
	for w in 0 .. nw {
		cw[w] = nch * w / nw
	}
	mut sc := []FaDenseScat{len: nw}
	fw_run(nw, fn [l, f, mn, mult, nw, nch, rows0, mut sc] (w int) {
		c_lo := nch * w / nw
		sc[w] = fa_dense_scatter_rows(l, f, mn, mult, nw, c_lo, nch * (w + 1) / nw, rows0[c_lo])
	})
	mut marks := []FaDenseMarks{len: nw}
	fw_run(nw, fn [sc, pfr, pcn, rows0, cw, mut marks] (b int) {
		marks[b] = fa_dense_scatter_mark(sc, b, pfr, pcn, rows0, cw)
	})
	return marks
}

// g_fa_dense_paged counts the workers' dense groupings whose two mark arrays were paged scratch
// (fused_dense_pages_test.v). fa_dense_pages_env_off (CX_FUSED_DENSE_PAGES=0) and
// g_fa_dense_pages_off (a test's): heap arrays, as before (cx-core-code#309; a measurement reads
// both).
__global g_fa_dense_paged = u64(0)
__global g_fa_dense_pages_off = false

const fa_dense_pages_env_off = os.getenv('CX_FUSED_DENSE_PAGES') == '0'

// fa_dense_groups_par is fa_dense_groups on nw workers (cx-core-code#309; TPC-H q4's $late: 3.8
// million kept rows, 1.4 million order keys, walked on one thread behind a -1 fill of 6 million
// offsets). Three passes, each on the workers: (1) each chunk's least and greatest key; (2) the
// marks — the offsets are cut into nw ranges and each worker walks the rows in order for the keys
// of its range, writing a key's first row and count at its offset (no offset has two writers, and
// a worker reads only the chunks whose keys reach its range: one in nw of them when the keys are
// clustered as an order key's are); (3) the numbering — the firsts met per chunk give each chunk's
// first group, and each worker walks its chunks' rows writing the groups that open there. The
// groups, their order (first appearance), first rows, counts and keys are the one-thread walk's
// whatever nw is. none: the keys' span is too wide, as the one-thread walk answers.
fn fa_dense_groups_par(l &cx.ShapedRecordList, f int, nw int) ?FaGroups {
	nch := l.chunks.len
	mut rows0 := []int{len: nch + 1}
	for k, ch in l.chunks {
		rows0[k + 1] = rows0[k] + ch.rows
	}
	total := rows0[nch]
	if total == 0 {
		return none
	}
	mut cmn := []i64{len: nch}
	mut cmx := []i64{len: nch}
	pmn := unsafe { &i64(cmn.data) }
	pmx := unsafe { &i64(cmx.data) }
	fw_run_pass(nw, fn [l, f, nch, nw, pmn, pmx] (w int) {
		fa_dense_minmax(l, f, nch * w / nw, nch * (w + 1) / nw, pmn, pmx)
	})
	mut mn := i64(max_i64)
	mut mx := i64(min_i64)
	for k in 0 .. nch {
		mn = if cmn[k] < mn { cmn[k] } else { mn }
		mx = if cmx[k] > mx { cmx[k] } else { mx }
	}
	d := mx - mn
	if d < 0 || d >= i64(fa_dense_span_max) || d >= i64(2) * i64(total) + i64(fa_dense_span_pad) {
		return none
	}
	span := int(d) + 1
	// cx-core-code#309: the two arrays of one cell a key value are this pass's alone (the groups
	// keep neither), so they are its paged scratch — fresh pages, zero as mapped, each first
	// written by the worker that owns its offsets (fa_dense_mark), unmapped when the groups are
	// numbered — where a heap array is zero-filled here, before any worker starts (q04's $late:
	// 24 MB each). Small arrays, another system or a refused mapping: the heap's, as before.
	mut scr := FaScratch{}
	defer {
		scr.release()
	}
	mut fr := []int{}
	mut cn := []int{}
	if !fa_dense_pages_env_off && !g_fa_dense_pages_off {
		fr = fa_scratch[int](mut scr, span)
		cn = fa_scratch[int](mut scr, span)
	}
	if scr.maps.len == 2 {
		g_fa_dense_paged++
	} else {
		fr = []int{len: span}
		cn = []int{len: span}
	}
	pfr := unsafe { &int(fr.data) }
	pcn := unsafe { &int(cn.data) }
	// piece 118 (dense_scatter): how many chunk reads the ranges' workers would make — a chunk is
	// read by every range its keys reach. Keys in runs (an order key's): about one read a chunk;
	// keys spread over every chunk (a customer key's): nw reads a chunk. Past half again the
	// chunks, the rows are read once and handed to their ranges (fa_dense_scatter_marks).
	mut reads := i64(0)
	for w in 0 .. nw {
		k_lo := mn + i64(span) * i64(w) / i64(nw)
		k_hi := mn + i64(span) * i64(w + 1) / i64(nw)
		for k in 0 .. nch {
			if l.chunks[k].rows != 0 && cmx[k] >= k_lo && cmn[k] < k_hi {
				reads++
			}
		}
	}
	mut marks := []FaDenseMarks{}
	if !fa_dense_scatter_env_off && !g_fa_dense_scatter_off && reads * 2 > i64(nch) * 3 {
		marks = fa_dense_scatter_marks(l, f, mn, span, nw, pfr, pcn, rows0)
		g_fa_dense_scatter++
	} else {
		marks = []FaDenseMarks{len: nw}
		fw_run_pass(nw, fn [l, f, mn, span, nw, pfr, pcn, cmn, cmx, mut marks] (w int) {
			x_lo := int(i64(span) * i64(w) / i64(nw))
			x_hi := int(i64(span) * i64(w + 1) / i64(nw))
			marks[w] = fa_dense_mark(l, f, mn, x_lo, x_hi, pfr, pcn, cmn, cmx)
		})
	}
	mut g0 := []int{len: nch + 1}
	for k in 0 .. nch {
		mut s := 0
		for m in marks {
			s += m.per[k]
		}
		g0[k + 1] = g0[k] + s
	}
	n := g0[nch]
	mut first := []int{len: n}
	mut counts := []int{len: n}
	mut dkeys := []i64{len: n}
	pfirst := unsafe { &int(first.data) }
	pcounts := unsafe { &int(counts.data) }
	pdkeys := unsafe { &i64(dkeys.data) }
	fw_run_pass(nw, fn [l, f, mn, pfr, pcn, nch, nw, rows0, g0, pfirst, pcounts, pdkeys] (w int) {
		c_lo := nch * w / nw
		c_hi := nch * (w + 1) / nw
		fa_dense_fill(l, f, mn, pfr, pcn, c_lo, c_hi, rows0[c_lo], g0[c_lo], pfirst, pcounts, pdkeys)
	})
	g_fa_dense_par++
	return FaGroups{
		n:      n
		first:  first
		counts: counts
		dkeys:  dkeys
	}
}

// fa_int_map_off (CX_FUSED_INT_MAP=0): a [?to-map] of an int-key grouping with an int answer is
// built entry by entry as before (cx-core-code#309's lazy map off; a measurement reads both)
const fa_int_map_off = os.getenv('CX_FUSED_INT_MAP') == '0'

// FaKV is the source of the lazy map fa_int_to_map answers: the groups' int keys in the answer's
// order and each one's int, as the eager path makes the entries (an int key, the int's node) when
// a read first needs them.
struct FaKV {
	keys []i64
	vals []i64
}

fn (z FaKV) lazy_entries() []cx.MapEntry {
	mut es := []cx.MapEntry{cap: z.keys.len}
	for i, k in z.keys {
		es << cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(k)
			value:     cx.mk_int(z.vals[i])
		}
	}
	return es
}

// g_fa_ord_ident counts the [?to-map]s made in the groups' own order with no order array (piece
// 105, fused_ord_ident_test.v). fa_ord_ident_env_off (CX_FUSED_ORD_IDENT=0) and g_fa_ord_ident_off
// (a test's): the order's array made and walked, as before (a measurement reads both).
__global g_fa_ord_ident = u64(0)
__global g_fa_ord_ident_off = false

const fa_ord_ident_env_off = os.getenv('CX_FUSED_ORD_IDENT') == '0'

// fa_direct_map_off (CX_FUSED_DIRECT_MAP=0): fa_int_to_map's table is hashed whatever its keys
// (cx-core-code#309; a measurement reads both). fa_direct_map_span: the key values a key the
// table may span — at 6 its cells (an int each, 4 bytes) take at most the hashed table's least
// (12 bytes a slot, two slots a key at least: 24 bytes a key). It was 4 (a third); piece 71
// (dir_span): q21's $lates (~1.4 million keys of 1 .. 6,000,000, 4.2 key values a key) missed
// that bound and was hashed into 4 million slots (48 MB) on the caller's thread — fa_int_to_map's
// hashed insert, 4 of the caller's ~45 query samples (cell box-p-cea32, cx build --native, box-p);
// its direct table is 24 MB. CX_FUSED_DIR_SPAN=<n>: n key values a key (a measurement's)
const fa_direct_map_off = os.getenv('CX_FUSED_DIRECT_MAP') == '0'
const fa_direct_map_span = fa_dir_span_env()

fn fa_dir_span_env() int {
	v := os.getenv('CX_FUSED_DIR_SPAN').int()
	return if v > 0 { v } else { 6 }
}

// fa_int_to_map answers the map [?to-map] builds of a grouping's pairs ($key, X) — one int key
// part, X output `x1`, an int the kernels fold (fa_out_int: the count, a distinct count, an int
// sum, max or min) — the groups in order `ord`, as a lazy map with the lookup table
// fl_lookup_table would make of its entries kept beside it (fl_pre_put): one slot a key, its value
// the group's int. A later kernel's [$map:get M K] reads the table; the entries and the map's own
// index are made only when another read needs them (cx-core-code#309: TPC-H q21's $supps and
// $lates, 1.5 million keys each, were built entry by entry with their index and then read back
// into a table by each kernel that used them). none — a key column that is no int column, a key
// twice — and the eager path answers.
@[direct_array_access]
fn fa_int_to_map(l &cx.ShapedRecordList, fp &FaPlan, g &FaGroups, answers []&FaAnswer, x1 int, ord []int) ?cx.Node {
	// cx-core-code#309 piece 105 (ord_ident): the caller's promise that the answer's groups are
	// the groups in their own order, handed with no order array — no walk of it
	own := g.ord_ident && ord.len == 0
	n := if own { g.n } else { ord.len }
	if n == 0 {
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
		if fp.runs {
			g_fa_run_keys++
		}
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
	// the answer in the groups' own order (no [order-by], [limit] or [where] after the grouping
	// reordered or dropped one): the groups' keys are the map's as they are, and so are the ints
	// of an output the kernels folded into its answer (cx-core-code#309) — neither array is
	// written after this
	mut ident := n == g.n && gk.len == n
	if own && !ident {
		return none
	}
	if ident && !own {
		for i in 0 .. n {
			if ord[i] != i {
				ident = false
				break
			}
		}
	}
	mut xo := x1
	for fp.outs[xo].op == .alias {
		xo = fp.outs[xo].a
	}
	oo := fp.outs[xo]
	held := ident && oo.op != .count && !(oo.op == .sum && fp.isum[oo.col]) && !isnil(answers[xo])
		&& answers[xo].ints.len == n
	mut keys := []i64{}
	mut vals := []i64{}
	if ident {
		keys = unsafe { gk }
	} else {
		keys = []i64{len: n}
		for i, gi in ord {
			keys[i] = gk[gi]
		}
	}
	if held {
		vals = unsafe { answers[xo].ints }
	} else if own {
		vals = []i64{len: n}
		for i in 0 .. n {
			vals[i] = fa_int_at(fp, g, answers, xo, i)
		}
	} else {
		vals = []i64{len: n}
		for i, gi in ord {
			vals[i] = fa_int_at(fp, g, answers, xo, gi)
		}
	}
	flags := cx.entries_flags([
		cx.MapEntry{
			key_type:  .int_type
			key_value: cx.sv_of(keys[0])
			value:     cx.mk_int(vals[0])
		},
	])
	// keys that lie close together (cx-core-code#309: q21's 1.5 million order keys of 1 ..
	// 6,000,000): a table of one cell a key value in [min, max], written and read by the key
	// itself — no hash, and keys met in order are met in the table's order
	// cx-core-code#309: a key in order's groups in their own order hold their keys ascending and
	// distinct — the bounds are the two ends, the table filled on the workers (fused_agg_map_fill.v)
	sorted := fp.runs && ident && fa_map_fill_on(n)
	mut kmin := keys[0]
	mut kmax := keys[0]
	if sorted {
		kmax = keys[n - 1]
	} else {
		for k in keys {
			kmin = if k < kmin { k } else { kmin }
			kmax = if k > kmax { k } else { kmax }
		}
	}
	span := u64(kmax) - u64(kmin)
	if !fa_direct_map_off && span < u64(fa_direct_map_span) * u64(n) + 1024 {
		// cx-core-code#309 piece 97 (dir_bits): a key in order's groups in their own order hold
		// their keys ascending and distinct — a key's value index is its rank, the table a bit a
		// key value and a rank a word (fa_dir_bits_of), written on the workers
		if fp.runs && ident && kmax >= kmin && fa_dir_bits_on() {
			bp := fa_dir_bits_of(keys, keys[0], keys[n - 1], vals) or {
				return none // a key out of order: the eager path decides
			}
			bmv := cx.mk_lazy_map(n, flags, FaKV{
				keys: keys
				vals: vals
			})
			fl_pre_put(bmv, bp)
			g_fa_direct_maps++
			g_fa_dir_bits++
			if sorted {
				g_fa_map_fill_par++
			}
			return bmv
		}
		mut dp := &FlLookup{
			nk:   1
			dir:  true
			dmin: kmin
			slot: []int{len: int(span) + 1}
			ints: vals
			full: true
		}
		dps := unsafe { &int(dp.slot.data) }
		if sorted && kmax >= kmin {
			if !fa_dir_fill_par(dps, keys, kmin, kmax) {
				return none // a key out of order: the eager path decides
			}
			g_fa_map_fill_par++
		}
		for i in 0 .. n {
			if sorted && kmax >= kmin {
				break
			}
			d := int(u64(keys[i]) - u64(kmin))
			unsafe {
				if dps[d] != 0 {
					return none // a key twice: never a grouping's, the eager path decides
				}
				dps[d] = i + 1
			}
		}
		dmv := cx.mk_lazy_map(n, flags, FaKV{
			keys: keys
			vals: vals
		})
		fl_pre_put(dmv, dp)
		g_fa_direct_maps++
		return dmv
	}
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut p := &FlLookup{
		nk:   1
		mask: u64(size - 1)
		keys: []i64{len: size}
		slot: []int{len: size}
		ints: vals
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
	mv := cx.mk_lazy_map(n, flags, FaKV{
		keys: keys
		vals: vals
	})
	fl_pre_put(mv, p)
	return mv
}
