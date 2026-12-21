@[has_globals]
module code

import cx
import os
import time

// fused_agg_part.v — the aggregate kernels over many groups (cx-core-code#162; columnar.md §5.6).
//
// With many groups (H2O q3's 100,000, q10's ten million) the ranges' local tables of fused_agg.v
// each hold most of the groups, and their merge is one core's walk over all of them. Here the
// groups are partitioned by their key's hash instead: each worker hashes its chunk range's keys and
// lists its rows by partition; each partition then belongs to one worker, which walks the
// partition's rows in row order — every group's rows, in row order, on one worker — finds the
// groups in first-appearance order within the partition, and folds each group's values as the
// walker folds them (the exact left fold, D3 (c)). The groups' global order is their first rows'
// order: a rank over the rows that open a group. No answer depends on the worker count.

// fa_part_estimate answers whether the list's first chunk alone opens more than `lim` groups.
fn fa_part_estimate(l &cx.ShapedRecordList, fp &FaPlan, lim int) bool {
	ch := l.chunks[0]
	k := fp.kk()
	// (piece P23, slice G: the codes die here — the statement's arena's on its threads)
	mut codes := sg_tmp[i64](ch.rows * k)
	fa_codes(ch, fp, 0, mut codes)
	// cx-core-code#339 S2-fix (c): the wide slots follow the route (g2's pack route: narrow)
	mut t := fa_route_table(fp)
	// the groups it can find before it answers, sized once (cx-core-code#273 piece P4: no growth)
	t.reserve(if ch.rows < lim + 1 { ch.rows } else { lim + 1 })
	for i in 0 .. ch.rows {
		_, _ := t.find(codes, i * k)
		if t.n > lim {
			return true
		}
	}
	return false
}

// fa_fan_rows — a near-unique packed key's partitions hold about this many rows at most, so a
// partition's table (a slot and a code a group) stays in the worker's cache; fa_fan_max — the most
// partitions a worker (the list pass keeps one write stream a partition and run array)
const fa_fan_rows = 65536
const fa_fan_max = 16

// fa_part_fan answers how many partitions a worker a packed key's runs take (cx-private#1957, H2O
// q10: six parts, 1e7 groups in 1e7 rows). A key whose first chunk opens a group on 19 rows of 20
// is near-unique: with one partition a worker each partition's table holds a group for nearly every
// row of it and its probes miss the cache (16 workers, 625,000 groups each: 60 ms of 147), so the
// rows are listed in 2, 4, 8 or 16 partitions a worker — the fewest that leave a partition
// fa_fan_rows rows — and each worker folds its partitions one after another, each from a table
// that fits. A partition is still every row of its groups in row order, so the groups, their
// order (first rows) and every fold are the same for any count of partitions.
fn fa_part_fan(l &cx.ShapedRecordList, fp &FaPlan, t int) int {
	ch := l.chunks[0]
	nch := l.chunks.len
	if !fp.pack || t < 2 || ch.rows < 4096 {
		return 1
	}
	k := fp.kk()
	mut codes := []i64{len: ch.rows * k}
	fa_codes(ch, fp, 0, mut codes)
	mut tb := fa_table(k)
	tb.reserve(ch.rows)
	for i in 0 .. ch.rows {
		_, _ := tb.find(codes, i * k)
	}
	if i64(tb.n) * 20 < i64(ch.rows) * 19 {
		return 1
	}
	w := if t > nch { nch } else { t }
	// a key whose partitions fold into records (fa_irun_rec_ok): partitions of fa_rec_rows rows, so
	// a partition's record array (32 bytes a slot, sized from its rows) fits L2
	rec := fa_irun_rec_ok(fp)
	lim := if g_fa_fan_rows > 0 {
		g_fa_fan_rows
	} else if rec {
		fa_rec_rows
	} else {
		fa_fan_rows
	}
	fmax := if rec { fa_rec_fan_max } else { fa_fan_max }
	per := l.starts[nch] / w
	mut fan := 1
	if rec && per > lim {
		fan = 2
	}
	for fan < fmax && per / fan > lim {
		fan *= 2
	}
	return fan
}

// fa_irun_fold_span folds partitions [p_lo, p_hi) of the runs one after another (one worker's
// share when a worker has several: fa_part_fan).
fn fa_irun_fold_span(l &cx.ShapedRecordList, fp &FaPlan, cols []&cx.Column, dicts []&cx.Column, p_lo int, p_hi int) []&FaLocal {
	mut out := []&FaLocal{cap: p_hi - p_lo}
	// records (fp.irun_rec): one table the worker keeps for its partitions, sized once for the
	// largest of them
	mut tab := []FaRec{}
	if fp.irun_rec {
		mut most := 0
		for pp in p_lo .. p_hi {
			segs := fa_irun_segs(fp, pp)
			mut nr := 0
			for sg := 0; sg < segs.len; sg += 2 {
				nr += segs[sg + 1] - segs[sg]
			}
			if nr > most {
				most = nr
			}
		}
		tab = []FaRec{len: fa_rec_cap(most)}
	}
	for pp in p_lo .. p_hi {
		lo := fa_irun_fold(l, fp, cols, dicts, fa_irun_segs(fp, pp), mut tab)
		out << lo
		if lo.bail {
			break
		}
	}
	return out
}

// fa_part_rank_span answers fa_part_rank_of for partitions [a, b) (one worker's share).
fn fa_part_rank_span(locs []&FaLocal, a int, b int, bits &u64, base &int) [][]int {
	mut out := [][]int{cap: b - a}
	for pp in a .. b {
		out << fa_part_rank_of(locs[pp], bits, base)
	}
	return out
}

// fa_part_scatter_span scatters partitions [a, b) (one worker's share; fa_part_scatter).
fn fa_part_scatter_span(fp &FaPlan, locs []&FaLocal, rks [][]int, a int, b int, first &int, counts &int, isum &i64, answers []&FaAnswer) {
	for pp in a .. b {
		fa_part_scatter(fp, locs[pp], rks[pp], first, counts, isum, answers)
	}
}

// fa_part_of hashes rows [row0, row0 + n) (chunks [c_lo, c_hi)) into `np` partitions: each row's
// partition in prow, and the count of each partition's rows in the range.
fn fa_part_of(l &cx.ShapedRecordList, fp &FaPlan, c_lo int, c_hi int, row0 int, np int, prow &u8) []int {
	k := fp.kk()
	mut cnt := []int{len: np}
	mut codes := []i64{len: cx.chunk_rows_max * k}
	mut row := row0
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		fa_codes(ch, fp, row, mut codes)
		for i in 0 .. ch.rows {
			h := fa_hash(codes, i * k, k)
			pp := int((h >> 40) % u64(np))
			unsafe {
				prow[row + i] = u8(pp)
			}
			cnt[pp]++
		}
		row += ch.rows
	}
	return cnt
}

// fa_part_list writes the range's rows into their partitions' lists, at each partition's next
// slot (start[p]), in row order.
fn fa_part_list(row0 int, n int, start []int, prow &u8, rows &int) {
	mut cur := start.clone()
	for r in row0 .. row0 + n {
		pp := int(unsafe { prow[r] })
		unsafe {
			rows[cur[pp]] = r
		}
		cur[pp]++
	}
}

// FaStep finds the chunk of ascending rows by stepping forward from the last one (a partition's
// rows are in row order), no search per row.
struct FaStep {
mut:
	chi int = -1
	c0  int
	c1  int
	ch  &cx.Chunk = unsafe { nil }
}

// at answers row r's index in its chunk (s.ch); r is at or after the previous row.
@[inline]
fn (mut s FaStep) at(l &cx.ShapedRecordList, r int) int {
	for r >= s.c1 {
		s.chi++
		s.c0 = l.starts[s.chi]
		s.c1 = l.starts[s.chi + 1]
		s.ch = l.chunks[s.chi]
	}
	return r - s.c0
}

// FaLocal is one partition's groups: in first-appearance order within the partition, folded.
struct FaLocal {
mut:
	bail    bool
	g       FaGroups
	answers []&FaAnswer
	// records (fa_irun_fold_rec): the partition's groups, one record each in first-row order;
	// g.n is their count and g.first / g.counts / answers are empty
	recs []FaRec
}

// https://github.com/cx-home/cx-core-code/issues/270 (design slice 6, records; H2O g10: 1e7 groups
// in 1e7 rows, fold 38.5 ms of 103.8, 3,300 of its 4,667 samples growing arrays — box-p-pc270zd,
// box-p-p6a2): a near-unique packed key whose only folds are one walked float [$sum] or
// [$math:mean] and a count folds each partition into ONE table that is its record array — open
// addressing, 32 bytes a slot: the packed code, the float's open sum, the count, the first row and
// the group's index in first-row order. The table is sized once from the partition's rows (at most
// a group a row) out of a buffer the worker keeps for its partitions, so nothing grows in the walk;
// the partitions are sized so their tables fit L2 (fa_rec_rows rows: 16,384 slots, 512 KB); the
// records are then moved, in first-row order, into one dense array (which clears the table for the
// worker's next partition), and fa_part_bits / fa_part_rank_of / fa_part_scatter read one record a
// group. The groups (first rows), their order and the folds — a [$sum]'s RULING SUM-270 (a) blocks
// of sum_block_rows cells by count, a mean's one left fold from 0.0 — are today's, so the bytes are.
struct FaRec {
mut:
	code  i64
	sum   f64
	cnt   u32
	first u32
	gi    u32
	pad   u32
}

const fa_rec_rows = 10240
const fa_rec_fan_max = 64

// fa_rec_cap answers a record table's slots for a partition of nr rows: a power of two at least
// half again its rows (a group a row at most).
fn fa_rec_cap(nr int) int {
	mut c := 1024
	for c < nr + nr / 2 {
		c *= 2
	}
	return c
}

// fa_irun_rec_ok answers whether a packed key's fold is records' shape: one read column, a float
// without nulls, whose one aggregate is a [$sum] or [$math:mean], and otherwise only the key and
// the count.
fn fa_irun_rec_ok(fp &FaPlan) bool {
	if !fp.pack || fa_irun_recs_env_off || g_fa_irun_recs_off || fp.cols.len != 1 || !fp.flt[0]
		|| fp.nul[0] || !fp.lay[0] {
		return false
	}
	mut folds := 0
	for o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count] {
			continue
		}
		if o.op in [.sum, .mean] && o.col == 0 && !o.skip {
			folds++
			continue
		}
		return false
	}
	return folds == 1
}

// fa_irun_fold_rec is fa_irun_fold for records (fp.irun_rec; see FaRec).
@[direct_array_access]
fn fa_irun_fold_rec(l &cx.ShapedRecordList, fp &FaPlan, segs []int, mut tab []FaRec) &FaLocal {
	mut nr := 0
	for sg := 0; sg < segs.len; sg += 2 {
		nr += segs[sg + 1] - segs[sg]
	}
	mut lo := &FaLocal{}
	cap := fa_rec_cap(nr)
	if tab.len < cap {
		// one sizing, before the walk (a worker's span sizes it once for its largest partition)
		tab = []FaRec{len: cap}
	}
	mask := u32(cap - 1)
	mut oi_f := 0
	for oi, o in fp.outs {
		if o.op in [.sum, .mean] {
			oi_f = oi
		}
	}
	mean := fp.outs[oi_f].op == .mean
	ent := unsafe { &u32(fp.irun_ent.data) }
	hsh := unsafe { &u32(fp.irun_hash.data) }
	pcd := unsafe { &i64(fp.irun_code.data) }
	rf := unsafe { &f64(fp.irun_f[0].data) }
	st := unsafe { &int(l.starts.data) }
	mut tb := unsafe { &FaRec(tab.data) }
	// a [$sum]'s finished blocks by group, made only when a group reaches sum_block_rows cells
	mut wt := []f64{}
	mut n := u32(0)
	for sg := 0; sg < segs.len; sg += 2 {
		for j in segs[sg] .. segs[sg + 1] {
			pk := unsafe { pcd[j] }
			v := unsafe { rf[j] }
			mut sl := fa_slot(unsafe { hsh[j] }) & mask
			for {
				mut r := unsafe { &tb[sl] }
				if r.cnt == 0 {
					e := unsafe { ent[j] }
					r.code = pk
					r.sum = 0.0 + v
					r.cnt = 1
					r.first = u32(unsafe { st[int(e >> 16)] } + int(e & 0xffff))
					r.gi = n
					n++
					break
				}
				if r.code == pk {
					c := r.cnt
					if !mean && c % u32(sum_block_rows) == 0 {
						if wt.len == 0 {
							wt = []f64{len: nr}
						}
						wt[int(r.gi)] += r.sum
						r.sum = 0.0
					}
					r.sum += v
					r.cnt = c + 1
					break
				}
				sl = (sl + 1) & mask
			}
		}
	}
	// the records in first-row order, the table cleared for the worker's next partition
	mut recs := []FaRec{len: int(n)}
	pr := unsafe { &FaRec(recs.data) }
	if n > 0 {
		for x in 0 .. cap {
			r := unsafe { tb[x] }
			if r.cnt == 0 {
				continue
			}
			unsafe {
				pr[r.gi] = r
				tb[x] = FaRec{}
			}
			if wt.len > 0 {
				unsafe {
					pr[r.gi].sum = wt[int(r.gi)] + r.sum
				}
			}
		}
	}
	lo.g.n = int(n)
	lo.recs = recs
	g_fa_irun_rec_runs++
	return lo
}

// fa_part_at answers item q's row and its index in its chunk (s.ch): the q-th of `rows`.
@[inline]
fn fa_part_at(l &cx.ShapedRecordList, fp &FaPlan, rows []int, elo int, q int, mut s FaStep) (int, int) {
	if elo >= 0 {
		e := unsafe { (&u32(fp.ipart_ent.data))[elo + q] }
		chi := int(e >> 16)
		i := int(e & 0xffff)
		s.ch = l.chunks[chi]
		return l.starts[chi] + i, i
	}
	r := unsafe { (&int(rows.data))[q] }
	return r, s.at(l, r)
}

// fa_part_fold finds and folds the groups of the partition whose rows (ascending) are `rows`, or
// with elo >= 0 the intern's partition entries [elo, ehi) of a one-part text key, whose groups are
// its strings' local codes (first-appearance order in the partition's row order, fa_intern_part).
// The per-row loops read and write the arrays through their buffers (no bounds check or copy).
fn fa_part_fold(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, rows []int, elo int, ehi int) &FaLocal {
	nr := if elo >= 0 { ehi - elo } else { rows.len }
	k := fp.parts.len
	nc := fp.cols.len
	mut lo := &FaLocal{}
	kk := fp.kk()
	mut t := fa_table(kk)
	mut kc := []i64{len: kk}
	pkc := unsafe { &i64(kc.data) }
	mut lg := []int{len: nr}
	plg := unsafe { &int(lg.data) }
	// each text key part's codes, read through their buffer
	mut tcs := []&u32{len: k, init: unsafe { nil }}
	for x in 0 .. k {
		if fp.ktext[x] {
			tcs[x] = unsafe { &u32(fp.tcodes[x].data) }
		}
	}
	mut cur := FaStep{}
	mut g := FaGroups{}
	mut grows0 := -1
	mut n_q3 := 0
	unp := u32(fp.ipart_np)
	mut ng := 0
	mut kno := -1
	mut pm := FkMemo{}
	mut qa := 0
	for qa < nr {
		if fk_on && elo >= 0 {
			// the native kernel (cx-core-code#169, fused_kernel): a run of the partition's entries
			// in one chunk, its groups and int folds in one C loop; a chunk it declines is the V
			// loop's to the end of its run
			ech := int(unsafe { (&u32(fp.ipart_ent.data))[elo + qa] } >> 16)
			if ech != kno {
				kn, ng2 := fk_part_run(l, p, fp, elo, qa, nr, tcs[0], unp, ng, plg, mut g, mut pm)
				ng = ng2
				if kn < 0 {
					lo.bail = true
					return lo
				}
				if kn > 0 {
					qa += kn
					continue
				}
				kno = ech
			}
		}
		r, i := fa_part_at(l, fp, rows, elo, qa, mut cur)
		ch := cur.ch
		mut gi := 0
		mut fresh := false
		if elo >= 0 {
			// the row's group is its string's local code in the partition
			gi = int(unsafe { tcs[0][r] } / unp)
			if gi > ng {
				lo.bail = true
				return lo
			}
			fresh = gi == ng
			if fresh {
				ng++
			}
		} else {
			for x, f in fp.parts {
				v := if fp.ktext[x] {
					i64(unsafe { tcs[x][r] })
				} else if fp.kdict[x] {
					i64(ch.col(f).dict_index(i))
				} else {
					ch.col(f).int_value(i)
				}
				if fp.pack {
					// the parts packed into one code (fused_agg_pack.v)
					pv := (v - fp.pbase[x]) << u64(fp.pshift[x])
					unsafe {
						pkc[0] = if x == 0 { pv } else { pkc[0] | pv }
					}
					continue
				}
				unsafe {
					pkc[x] = v
				}
			}
			gi, fresh = t.find(kc, 0)
			if qa + 1 == fa_size_probe - fa_size_probe / 4 {
				n_q3 = t.n
			} else if qa + 1 == fa_size_probe {
				// a key that still opens a group on most rows of the probe's last quarter is near-unique
				// in the partition: its table and the groups' slots are sized once for the groups the
				// rest of its rows open at that rate (an eighth over, at most a group a row)
				if nr > fa_size_probe && (t.n - n_q3) * 2 > fa_size_probe / 4 {
					est := i64(t.n) + i64(nr - fa_size_probe) * i64(t.n - n_q3) / i64(fa_size_probe / 4)
					m := if est + est / 8 < i64(nr) { int(est + est / 8) } else { nr }
					t.reserve(m)
					g.first.ensure_cap(m)
					g.counts.ensure_cap(m)
					g.isum.ensure_cap(m * nc)
					g.inn.ensure_cap(m * nc)
					g_fa_table_sized++
				}
				grows0 = t.grows
			}
		}
		if fresh {
			// the new group's slots, written into the grown buffers (no push per slot)
			unsafe {
				g.first.grow_len(1)
				g.counts.grow_len(1)
				g.isum.grow_len(nc)
				g.inn.grow_len(nc)
				(&int(g.first.data))[gi] = r
				(&int(g.counts.data))[gi] = 0
				for ci in 0 .. nc {
					(&i64(g.isum.data))[gi * nc + ci] = 0
					(&int(g.inn.data))[gi * nc + ci] = 0
				}
			}
		}
		pcnt := unsafe { &int(g.counts.data) }
		psum := unsafe { &i64(g.isum.data) }
		pnn := unsafe { &int(g.inn.data) }
		unsafe {
			pcnt[gi]++
			plg[qa] = gi
		}
		// an int column only summed or averaged: the checked left fold, in row order, over the
		// cells it reads (a mean's every prefix within ±2^53: fa_plan)
		for ci in 0 .. nc {
			if !fp.isum[ci] {
				continue
			}
			c := ch.col(p.exprs[fp.cols[ci]].field)
			if fp.nul[ci] && !c.valid_at(i) {
				continue
			}
			y := gi * nc + ci
			v := c.int_value(i)
			s := checked_add_i64(unsafe { psum[y] }, v) or {
				lo.bail = true
				return lo
			}
			unsafe {
				psum[y] = s
			}
			if fp.imean[ci] && (v > fa_exact_max || v < -fa_exact_max || s > fa_exact_max
				|| s < -fa_exact_max) {
				lo.bail = true
				return lo
			}
			unsafe {
				pnn[y]++
			}
		}
		qa++
	}
	g.n = if elo >= 0 { ng } else { t.n }
	if grows0 >= 0 && t.grows > grows0 {
		g_fa_table_late_grows += u64(t.grows - grows0)
	}
	// the layout within the partition: each group's values in row order
	mut lays := []&FaLayout{}
	g.offs = []int{len: g.n + 1}
	for gi in 0 .. g.n {
		g.offs[gi + 1] = g.offs[gi] + g.counts[gi]
	}
	if fk_on && elo >= 0 && fa_lay_rowwise(fp) {
		lays = fa_part_lay_rows(l, p, fp, rows, elo, nr, g.offs[..g.n], plg)
	}
	for ci in 0 .. nc {
		if lays.len == nc {
			break
		}
		mut ly := &FaLayout{}
		if fp.lay[ci] {
			mut slot := g.offs[..g.n].clone()
			psl := unsafe { &int(slot.data) }
			mut c2 := FaStep{}
			f := p.exprs[fp.cols[ci]].field
			if fp.nul[ci] {
				// a column with null cells (every reader skips them): the value and whether it is one
				if fp.flt[ci] {
					ly.flts = []f64{len: nr}
				} else {
					ly.ints = []i64{len: nr}
				}
				ly.ok = []bool{len: nr}
				for q in 0 .. nr {
					_, i := fa_part_at(l, fp, rows, elo, q, mut c2)
					c := c2.ch.col(f)
					x := slot[lg[q]]
					if fp.flt[ci] {
						ly.flts[x] = c.float_value(i)
					} else {
						ly.ints[x] = c.int_value(i)
					}
					ly.ok[x] = c.valid_at(i)
					slot[lg[q]]++
				}
			} else if fp.flt[ci] {
				ly.flts = []f64{len: nr}
				pf := unsafe { &f64(ly.flts.data) }
				for q in 0 .. nr {
					_, i := fa_part_at(l, fp, rows, elo, q, mut c2)
					unsafe {
						pf[psl[plg[q]]] = c2.ch.col(f).float_value(i)
						psl[plg[q]]++
					}
				}
			} else {
				ly.ints = []i64{len: nr}
				pi := unsafe { &i64(ly.ints.data) }
				for q in 0 .. nr {
					_, i := fa_part_at(l, fp, rows, elo, q, mut c2)
					unsafe {
						pi[psl[plg[q]]] = c2.ch.col(f).int_value(i)
						psl[plg[q]]++
					}
				}
			}
		}
		lays << ly
	}
	lo.answers = fa_answers(fp, g.n)
	fa_fold_range(fp, &g, lays, 0, g.n, lo.answers, []bool{})
	for a in lo.answers {
		if a.bail {
			lo.bail = true
			return lo
		}
	}
	lo.g = g
	return lo
}

// FkMemo is a partition's last native kernel (fused_kernel): the chunk shape it was found for (a
// width per column) and the column pointers of the run at hand, so a run of the same shape as the
// previous one calls it without building its source or looking it up.
struct FkMemo {
mut:
	ok  bool
	key []int
	vp  []voidptr
	f   voidptr
}

// fa_lay_rowwise reports whether the partition's laid-out columns can be laid out row by row:
// some column is, and none of them has a null cell.
fn fa_lay_rowwise(fp &FaPlan) bool {
	mut some := false
	for ci in 0 .. fp.cols.len {
		if fp.lay[ci] {
			if fp.nul[ci] {
				return false
			}
			some = true
		}
	}
	return some
}

// fa_part_lay_rows lays out the laid-out columns of the intern's partition entries [elo, elo + nr)
// row by row (cx-core-code#169's third kernel): every column's value of an entry goes to the same
// place (its group's next slot), so one slot per group serves them all. A run of entries in one
// chunk is the native kernel's (fk_lay_run); a run it declines is the V loop's.
fn fa_part_lay_rows(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, rows []int, elo int, nr int, offs []int, plg &int) []&FaLayout {
	nc := fp.cols.len
	mut lays := []&FaLayout{cap: nc}
	mut outs := []voidptr{cap: nc + 1}
	mut lcs := []int{cap: nc}
	for ci in 0 .. nc {
		mut ly := &FaLayout{}
		if fp.lay[ci] {
			if fp.flt[ci] {
				ly.flts = []f64{len: nr}
				outs << ly.flts.data
			} else {
				ly.ints = []i64{len: nr}
				outs << ly.ints.data
			}
			lcs << ci
		}
		lays << ly
	}
	mut slot := offs.clone()
	psl := unsafe { &int(slot.data) }
	pent := unsafe { &u32(fp.ipart_ent.data) }
	mut c2 := FaStep{}
	mut lm := FkMemo{}
	mut q := 0
	for q < nr {
		kn := fk_lay_run(l, p, fp, elo, q, nr, lcs, outs, plg, psl, mut lm)
		if kn > 0 {
			q += kn
			continue
		}
		ech := unsafe { pent[elo + q] } >> 16
		for q < nr && (unsafe { pent[elo + q] } >> 16) == ech {
			_, i := fa_part_at(l, fp, rows, elo, q, mut c2)
			gq := unsafe { plg[q] }
			x := unsafe { psl[gq] }
			for j, ci in lcs {
				c := c2.ch.col(p.exprs[fp.cols[ci]].field)
				if fp.flt[ci] {
					unsafe {
						(&f64(outs[j]))[x] = c.float_value(i)
					}
				} else {
					unsafe {
						(&i64(outs[j]))[x] = c.int_value(i)
					}
				}
			}
			unsafe {
				psl[gq] = x + 1
			}
			q++
		}
	}
	return lays
}

// fa_irun_fold codes and folds the groups of the partition whose run is entries [lo_e, hi_e) of a
// one-part text key (fa_intern_runs) in one walk: a row's string (the run's entry names its chunk
// and row — the one read by partition entry) is probed in the partition's table by the hash the
// run carries; its distinct strings take local codes 0, 1, ... in first-appearance order, which are
// the partition's groups; the row's code is written over its hash, and its read cells come from the
// run — the int folds in the walk, the layouts in a second pass over the run in the same order. The
// table holds each code's hash and a copy of its string's bytes in the partition's own buffer, so a
// probe compares against bytes the worker just wrote rather than a first row's string elsewhere in
// the column. Equal strings get equal codes (one hash, one partition) and different strings
// different ones, so the groups are the walker's.
fn fa_irun_fold(l &cx.ShapedRecordList, fp &FaPlan, cols []&cx.Column, dicts []&cx.Column, segs []int, mut tab []FaRec) &FaLocal {
	if fp.irun_rec {
		return fa_irun_fold_rec(l, fp, segs, mut tab)
	}
	// the run's entry ranges (lo, hi pairs, in row order: fa_irun_segs) — one, or a one-pass
	// list's blocks (https://github.com/cx-home/cx-core-code/issues/270 design slice 6)
	mut nr := 0
	for sg := 0; sg < segs.len; sg += 2 {
		nr += segs[sg + 1] - segs[sg]
	}
	nc := fp.cols.len
	mut lo := &FaLocal{}
	ent := unsafe { &u32(fp.irun_ent.data) }
	hsh := unsafe { &u32(fp.irun_hash.data) }
	mut mask := u32(1023)
	mut slots := []u32{len: 1024}
	mut ps := unsafe { &u32(slots.data) }
	mut hs := []u32{}
	mut offs := []int{len: 1}
	mut bytes := []u8{cap: 4096}
	// a packed tuple key (fp.pack): the groups' codes, probed by the code alone
	mut cs := []i64{}
	pcd := unsafe { &i64(fp.irun_code.data) }
	// the table sized once from the partition's first rows (fa_size_probe, as fa_part_fold sizes its own)
	mut n_q3 := 0
	mut grows := 0
	mut grows0 := -1
	mut g := FaGroups{}
	// the aggregates folded in the walk (fp.irun_walk): their outputs, read columns and running
	// values per group (a float's sum from 0.0, an int's max or min from the group's first cell)
	mut wout := []int{}
	mut wcol := []int{}
	mut wop := []int{} // 0 float sum/mean, 1 int max, 2 int min
	mut done := []bool{len: fp.outs.len}
	for oi, o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || fp.irun_walk.len == 0
			|| !fp.irun_walk[o.col] {
			continue
		}
		wout << oi
		wcol << o.col
		wop << if fp.flt[o.col] {
			0
		} else if o.op == .max {
			1
		} else {
			2
		}
		done[oi] = true
	}
	nw := wout.len
	mut wf := [][]f64{len: nw}
	// a walked float [$sum]: RULING SUM-270 (a)'s blocks — wf holds the group's open block of
	// 65,536 cells, wt the finished blocks' sums in order (FBlockSums), as the layout's fold and the
	// walker add them; a mean keeps the one left fold
	mut wt := [][]f64{len: nw}
	mut wsum := []bool{len: nw}
	for k in 0 .. nw {
		wsum[k] = wop[k] == 0 && fp.outs[wout[k]].op == .sum
	}
	mut wi := [][]i64{len: nw}
	// cx-core-code#273 piece P4: a selective selection's partition (fp.sel_sized) — the table and
	// the groups' slots sized once for a group a kept row before the fold, no probe and no growth
	if fp.sel_sized && fp.pack && nr > 0 {
		m := nr
		for u32(m) * 2 > mask {
			mask = mask * 2 + 1
		}
		if fa_sel_scr_on() {
			// cx-core-code#309 piece P22: the partition's table and buffers are the fold's own — each
			// is read before the fold returns (the groups' slots by fa_part_merge, the walked values
			// copied into the answers), none holds a reference — so they come from the statement's
			// arena; a buffer that grows past its size takes the heap, as before
			slots = fa_sel_tmp[u32](int(mask) + 1)
			hs = fa_sel_cap[u32](m)
			cs = fa_sel_cap[i64](m)
			for k in 0 .. nw {
				if wop[k] == 0 {
					wf[k] = fa_sel_cap[f64](m)
					if wsum[k] {
						wt[k] = fa_sel_cap[f64](m)
					}
				} else {
					wi[k] = fa_sel_cap[i64](m)
				}
			}
			g.first = fa_sel_cap[int](m)
			g.counts = fa_sel_cap[int](m)
			g.isum = fa_sel_cap[i64](m * nc)
			g.inn = fa_sel_cap[int](m * nc)
		} else {
			slots = []u32{len: int(mask) + 1}
			hs.ensure_cap(m)
			cs.ensure_cap(m)
			for k in 0 .. nw {
				if wop[k] == 0 {
					wf[k].ensure_cap(m)
					if wsum[k] {
						wt[k].ensure_cap(m)
					}
				} else {
					wi[k].ensure_cap(m)
				}
			}
			g.first.ensure_cap(m)
			g.counts.ensure_cap(m)
			g.isum.ensure_cap(m * nc)
			g.inn.ensure_cap(m * nc)
		}
		ps = unsafe { &u32(slots.data) }
		grows0 = 0
	}
	mut qn := 0
	for sg := 0; sg < segs.len; sg += 2 {
		for j in segs[sg] .. segs[sg + 1] {
			e := unsafe { ent[j] }
			chi := int(e >> 16)
			i := int(e & 0xffff)
			h := unsafe { hsh[j] }
			s := if fp.pack { '' } else { fa_text(cols[chi], dicts[chi], i) }
			pk := if fp.pack { unsafe { pcd[j] } } else { i64(0) }
			mut sl := fa_slot(h) & mask
			mut gi := 0
			mut fresh := false
			ph := unsafe { &u32(hs.data) }
			pcs := unsafe { &i64(cs.data) }
			po := unsafe { &int(offs.data) }
			pb := unsafe { &u8(bytes.data) }
			for {
				c1 := unsafe { ps[sl] }
				if c1 == 0 {
					gi = hs.len
					fresh = true
					hs << h
					if fp.pack {
						cs << pk
					} else {
						if s.len > 0 {
							unsafe { bytes.push_many(s.str, s.len) }
						}
						offs << bytes.len
					}
					unsafe {
						ps[sl] = u32(gi) + 1
					}
					if u32(hs.len) * 2 > mask {
						// grow: every code moves to its slot in a table twice the size
						mask = mask * 2 + 1
						grows++
						g_fa_table_grows++
						slots = []u32{len: int(mask) + 1}
						ps = unsafe { &u32(slots.data) }
						for c, hc in hs {
							mut t := fa_slot(hc) & mask
							for unsafe { ps[t] } != 0 {
								t = (t + 1) & mask
							}
							unsafe {
								ps[t] = u32(c) + 1
							}
						}
					}
					break
				}
				c := int(c1 - 1)
				if fp.pack {
					if unsafe { pcs[c] } == pk {
						gi = c
						break
					}
				} else if unsafe { ph[c] } == h {
					a := unsafe { po[c] }
					n := unsafe { po[c + 1] } - a
					if n == s.len && (n == 0 || unsafe { vmemcmp(pb + a, s.str, n) } == 0) {
						gi = c
						break
					}
				}
				sl = (sl + 1) & mask
			}
			unsafe {
				hsh[j] = u32(gi)
			}
			q := qn
			qn++
			if !fp.pack || fp.sel_sized {
				// a text key's partition holds its share of the groups (1/np of them, its table small):
				// the probe would read its early rows, nearly every one a new group, as near-unique and
				// size a table far past them (q3/q7 read 5 ms slower on q88) — only a packed key sizes
				// (a selective selection's partition is sized before the fold)
			} else if q + 1 == fa_size_probe - fa_size_probe / 4 {
				n_q3 = hs.len
			} else if q + 1 == fa_size_probe {
				// a key that still opens a group on most rows of the probe's last quarter is near-unique in
				// the partition: the table and the groups' slots are sized once for the groups the rest of
				// its rows open at that rate (an eighth over, at most a group a row)
				if nr > fa_size_probe && (hs.len - n_q3) * 2 > fa_size_probe / 4 {
					est := i64(hs.len) + i64(nr - fa_size_probe) * i64(hs.len - n_q3) / i64(fa_size_probe / 4)
					m := if est + est / 8 < i64(nr) { int(est + est / 8) } else { nr }
					for u32(m) * 2 > mask {
						mask = mask * 2 + 1
					}
					slots = []u32{len: int(mask) + 1}
					ps = unsafe { &u32(slots.data) }
					for c, hc in hs {
						mut t := fa_slot(hc) & mask
						for unsafe { ps[t] } != 0 {
							t = (t + 1) & mask
						}
						unsafe {
							ps[t] = u32(c) + 1
						}
					}
					hs.ensure_cap(m)
					for k in 0 .. nw {
						if wop[k] == 0 {
							wf[k].ensure_cap(m)
							if wsum[k] {
								wt[k].ensure_cap(m)
							}
						} else {
							wi[k].ensure_cap(m)
						}
					}
					if fp.pack {
						cs.ensure_cap(m)
					} else {
						offs.ensure_cap(m + 1)
					}
					g.first.ensure_cap(m)
					g.counts.ensure_cap(m)
					g.isum.ensure_cap(m * nc)
					g.inn.ensure_cap(m * nc)
					g_fa_table_sized++
				}
				grows0 = grows
			}
			if fresh {
				// the new group's slots, written into the grown buffers (no push per slot)
				unsafe {
					g.first.grow_len(1)
					g.counts.grow_len(1)
					g.isum.grow_len(nc)
					g.inn.grow_len(nc)
					(&int(g.first.data))[gi] = l.starts[chi] + i
					(&int(g.counts.data))[gi] = 0
					for ci in 0 .. nc {
						(&i64(g.isum.data))[gi * nc + ci] = 0
						(&int(g.inn.data))[gi * nc + ci] = 0
					}
				}
			}
			pcnt := unsafe { &int(g.counts.data) }
			psum := unsafe { &i64(g.isum.data) }
			pnn := unsafe { &int(g.inn.data) }
			unsafe {
				pcnt[gi]++
			}
			// the aggregates folded in the walk: the group's rows come in row order
			for k in 0 .. nw {
				ci := wcol[k]
				if wop[k] == 0 {
					v := unsafe { (&f64(fp.irun_f[ci].data))[j] }
					if fresh {
						wf[k] << 0.0
						if wsum[k] {
							wt[k] << 0.0
						}
					}
					unsafe {
						mut pf := &f64(wf[k].data)
						if wsum[k] {
							x := pcnt[gi] - 1
							if x != 0 && x % sum_block_rows == 0 {
								mut pt := &f64(wt[k].data)
								pt[gi] += pf[gi]
								pf[gi] = 0.0
							}
						}
						pf[gi] += v
					}
				} else {
					v := unsafe { (&i64(fp.irun_i[ci].data))[j] }
					if fresh {
						wi[k] << v
					} else {
						unsafe {
							mut pi := &i64(wi[k].data)
							if (wop[k] == 1 && v > pi[gi]) || (wop[k] == 2 && v < pi[gi]) {
								pi[gi] = v
							}
						}
					}
				}
			}
			// an int column only summed or averaged: the checked left fold, in row order, over the
			// cells it reads (a mean's every prefix within ±2^53: fa_plan)
			for ci in 0 .. nc {
				if !fp.isum[ci] {
					continue
				}
				if fp.nul[ci] && !unsafe { (&bool(fp.irun_ok[ci].data))[j] } {
					continue
				}
				y := gi * nc + ci
				v := unsafe { (&i64(fp.irun_i[ci].data))[j] }
				s2 := checked_add_i64(unsafe { psum[y] }, v) or {
					lo.bail = true
					return lo
				}
				unsafe {
					psum[y] = s2
				}
				if fp.imean[ci] && (v > fa_exact_max || v < -fa_exact_max || s2 > fa_exact_max
					|| s2 < -fa_exact_max) {
					lo.bail = true
					return lo
				}
				unsafe {
					pnn[y]++
				}
			}
		}
	}
	if grows0 >= 0 && grows > grows0 {
		g_fa_table_late_grows += u64(grows - grows0)
	}
	g.n = hs.len
	// the layout within the partition: each group's values in row order, read from the run
	mut lays := []&FaLayout{}
	g.offs = []int{len: g.n + 1}
	for gi in 0 .. g.n {
		g.offs[gi + 1] = g.offs[gi] + g.counts[gi]
	}
	for ci in 0 .. nc {
		mut ly := &FaLayout{}
		if fp.lay[ci] && !fp.irun_walk[ci] {
			g_fa_run_laid_cells += u64(nr)
			mut slot := g.offs[..g.n].clone()
			psl := unsafe { &int(slot.data) }
			if fp.flt[ci] {
				ly.flts = fa_unfilled[f64](nr)
				pf := unsafe { &f64(ly.flts.data) }
				rf := unsafe { &f64(fp.irun_f[ci].data) }
				for sg := 0; sg < segs.len; sg += 2 {
					for j in segs[sg] .. segs[sg + 1] {
						unsafe {
							gi := int(hsh[j])
							pf[psl[gi]] = rf[j]
							psl[gi]++
						}
					}
				}
			} else {
				ly.ints = fa_unfilled[i64](nr)
				pi := unsafe { &i64(ly.ints.data) }
				ri := unsafe { &i64(fp.irun_i[ci].data) }
				for sg := 0; sg < segs.len; sg += 2 {
					for j in segs[sg] .. segs[sg + 1] {
						unsafe {
							gi := int(hsh[j])
							pi[psl[gi]] = ri[j]
							psl[gi]++
						}
					}
				}
			}
			if fp.nul[ci] {
				// a column with null cells (every reader skips them): whether each slot's cell is one
				ly.ok = fa_unfilled[bool](nr)
				pk := unsafe { &bool(ly.ok.data) }
				rk := unsafe { &bool(fp.irun_ok[ci].data) }
				mut slot2 := g.offs[..g.n].clone()
				ps2 := unsafe { &int(slot2.data) }
				for sg := 0; sg < segs.len; sg += 2 {
					for j in segs[sg] .. segs[sg + 1] {
						unsafe {
							gi := int(hsh[j])
							pk[ps2[gi]] = rk[j]
							ps2[gi]++
						}
					}
				}
			}
		}
		lays << ly
	}
	lo.answers = fa_answers(fp, g.n)
	for k in 0 .. nw {
		mut a := lo.answers[wout[k]]
		if wop[k] == 0 {
			if fp.outs[wout[k]].op == .mean {
				for gi in 0 .. g.n {
					a.flts[gi] = wf[k][gi] / f64(g.counts[gi])
				}
			} else {
				for gi in 0 .. g.n {
					a.flts[gi] = wt[k][gi] + wf[k][gi]
				}
			}
		} else {
			for gi in 0 .. g.n {
				a.ints[gi] = wi[k][gi]
			}
		}
	}
	fa_fold_range(fp, &g, lays, 0, g.n, lo.answers, done)
	for a in lo.answers {
		if a.bail {
			lo.bail = true
			return lo
		}
	}
	lo.g = g
	return lo
}

// fa_answers allocates the folded outputs' arrays for n groups.
fn fa_answers(fp &FaPlan, n int) []&FaAnswer {
	return fa_answers_un(fp, n, []bool{})
}

// fa_answers_un is fa_answers with the cells of each distinct count `unf` marks not zero-filled:
// a pass that writes every group's cell before one is read (cx-core-code#309 piece 94,
// fa_run_two: the cells are written on the workers, a fill is a pass over them on this thread).
fn fa_answers_un(fp &FaPlan, n int, unf []bool) []&FaAnswer {
	mut answers := []&FaAnswer{}
	for oi, o in fp.outs {
		mut a := &FaAnswer{}
		if !(o.op in [.key, .nth, .kcast, .count, .alias, .post] || (o.op == .sum && fp.isum[o.col])) {
			if o.op == .top {
				a.lens = []int{len: n}
				if fp.flt[o.col] {
					a.flts = []f64{len: n * o.take}
					a.flt = true
				} else {
					a.ints = []i64{len: n * o.take}
				}
			} else if (o.op in [.max, .min, .sum] && !fp.flt[o.col]) || o.op == .ndistinct
			|| (o.op == .arith && fa_out_int(fp, oi)) {
				a.ints = if o.op == .ndistinct && oi < unf.len && unf[oi] {
					ss_array[i64](n)
				} else {
					[]i64{len: n}
				}
			} else {
				a.flts = []f64{len: n}
				a.flt = true
			}
		}
		if o.op in [.sum, .min, .max] && fp.nul[o.col] {
			a.nul = []bool{len: n}
		}
		answers << a
	}
	return answers
}

fn C.__builtin_popcountll(x u64) int

// fa_part_bits sets, in words [w0, w1) of bits (one bit a row), the bit of every group's first row
// in rows [w0 * 64, w1 * 64): a partition's first rows ascend, so its groups there are found by one
// binary search and read in order. The words are this worker's alone.
fn fa_part_bits(locs []&FaLocal, w0 int, w1 int, bits &u64) {
	r0 := w0 * 64
	r1 := w1 * 64
	for lo in locs {
		n := lo.g.n
		if lo.recs.len > 0 {
			// records (fa_irun_fold_rec): their first rows ascend
			rf := unsafe { &FaRec(lo.recs.data) }
			mut a := 0
			mut b := n
			for a < b {
				m := (a + b) / 2
				if int(unsafe { rf[m].first }) < r0 {
					a = m + 1
				} else {
					b = m
				}
			}
			for x := a; x < n; x++ {
				r := int(unsafe { rf[x].first })
				if r >= r1 {
					break
				}
				unsafe {
					bits[r >> 6] |= u64(1) << u64(r & 63)
				}
			}
			continue
		}
		f := unsafe { &int(lo.g.first.data) }
		mut a := 0
		mut b := n
		for a < b {
			m := (a + b) / 2
			if unsafe { f[m] } < r0 {
				a = m + 1
			} else {
				b = m
			}
		}
		for x := a; x < n; x++ {
			r := unsafe { f[x] }
			if r >= r1 {
				break
			}
			unsafe {
				bits[r >> 6] |= u64(1) << u64(r & 63)
			}
		}
	}
}

// fa_part_base writes, for each word w of [w0, w1), the count of set bits in words [w0, w) at
// base[w], and answers the range's count.
fn fa_part_base(w0 int, w1 int, bits &u64, base &int) int {
	mut c := 0
	for w in w0 .. w1 {
		unsafe {
			base[w] = c
		}
		c += C.__builtin_popcountll(unsafe { bits[w] })
	}
	return c
}

// fa_part_rank_of answers the global rank of each of partition lo's groups: the groups, over every
// partition, whose first row comes before its own — its first row's word's base plus the set bits
// below its own bit in the word. One step a group.
fn fa_part_rank_of(lo &FaLocal, bits &u64, base &int) []int {
	n := lo.g.n
	mut rk := []int{cap: n}
	unsafe {
		rk.len = n
	}
	pr := unsafe { &int(rk.data) }
	if lo.recs.len > 0 {
		rf := unsafe { &FaRec(lo.recs.data) }
		for x in 0 .. n {
			r := int(unsafe { rf[x].first })
			w := r >> 6
			unsafe {
				pr[x] = base[w] + C.__builtin_popcountll(bits[w] & ((u64(1) << u64(r & 63)) - 1))
			}
		}
		return rk
	}
	f := unsafe { &int(lo.g.first.data) }
	for x in 0 .. n {
		r := unsafe { f[x] }
		w := r >> 6
		unsafe {
			pr[x] = base[w] + C.__builtin_popcountll(bits[w] & ((u64(1) << u64(r & 63)) - 1))
		}
	}
	return rk
}

// Piece 81 (scatter_cols): a partition's groups are written to their ranks an output at a time
// (fa_part_scatter_cols) — the first rows, the counts and the int sums, then each output's cells
// through raw pointers, its kind read once — not a group at a time over every output (a copy of
// the output's plan and its kind's tests a group): H2O g1q10's ~10 million groups spent
// fa_part_scatter 3,786 of the query samples in its query window (cell box-p-cea34, cx build
// --native, box-p arm64). The cells written are the same. A top-N output, or sums not laid out a
// group at a time, keep the group loop. CX_FUSED_SCATTER_COLS=0 / g_fa_scatter_cols_off (a
// test's): the group loop, as before; g_fa_scatter_cols counts the partitions scattered so.
__global g_fa_scatter_cols = u64(0)
__global g_fa_scatter_cols_off = false

const fa_scatter_cols_env_off = os.getenv('CX_FUSED_SCATTER_COLS') == '0'

// fa_part_scatter_cols is fa_part_scatter an output at a time; false (nothing written) for a top-N
// output or arrays shorter than the groups.
@[direct_array_access]
fn fa_part_scatter_cols(fp &FaPlan, lo &FaLocal, rk []int, first &int, counts &int, isum &i64, answers []&FaAnswer) bool {
	nc := fp.cols.len
	n := lo.g.n
	if rk.len < n || lo.g.first.len < n || lo.g.counts.len < n || (nc > 0 && lo.g.isum.len < n * nc)
		|| lo.answers.len < fp.outs.len || answers.len < fp.outs.len {
		return false
	}
	for oi in 0 .. fp.outs.len {
		if fp.outs[oi].op == .top {
			return false
		}
		src := lo.answers[oi]
		if (src.flts.len > 0 && src.flts.len < n) || (src.flts.len == 0 && src.ints.len > 0 && src.ints.len < n)
			|| (src.nul.len > 0 && src.nul.len < n) {
			return false
		}
	}
	unsafe {
		pr := &int(rk.data)
		lf := &int(lo.g.first.data)
		lc := &int(lo.g.counts.data)
		for x in 0 .. n {
			gi := pr[x]
			first[gi] = lf[x]
			counts[gi] = lc[x]
		}
		if nc > 0 {
			li := &i64(lo.g.isum.data)
			for x in 0 .. n {
				d := pr[x] * nc
				sx := x * nc
				for ci in 0 .. nc {
					isum[d + ci] = li[sx + ci]
				}
			}
		}
		for oi in 0 .. fp.outs.len {
			src := lo.answers[oi]
			dst := answers[oi]
			if src.flts.len > 0 {
				sf := &f64(src.flts.data)
				mut df := &f64(dst.flts.data)
				for x in 0 .. n {
					df[pr[x]] = sf[x]
				}
			} else if src.ints.len > 0 {
				si := &i64(src.ints.data)
				mut di := &i64(dst.ints.data)
				for x in 0 .. n {
					di[pr[x]] = si[x]
				}
			}
			if src.nul.len > 0 {
				sn := &bool(src.nul.data)
				mut dn := &bool(dst.nul.data)
				for x in 0 .. n {
					dn[pr[x]] = sn[x]
				}
			}
		}
	}
	return true
}

// fa_part_scatter writes partition `lo`'s groups into the global arrays (first, counts, isum and
// the answers) at their ranks (rk: fa_part_rank_of).
fn fa_part_scatter(fp &FaPlan, lo &FaLocal, rk []int, first &int, counts &int, isum &i64, answers []&FaAnswer) {
	nc := fp.cols.len
	if lo.recs.len > 0 {
		fa_part_scatter_rec(fp, lo, rk, first, counts, answers)
		return
	}
	if !fa_scatter_cols_env_off && !g_fa_scatter_cols_off
		&& fa_part_scatter_cols(fp, lo, rk, first, counts, isum, answers) {
		g_fa_scatter_cols++
		return
	}
	for x in 0 .. lo.g.n {
		gi := rk[x]
		unsafe {
			first[gi] = lo.g.first[x]
			counts[gi] = lo.g.counts[x]
			for ci in 0 .. nc {
				isum[gi * nc + ci] = lo.g.isum[x * nc + ci]
			}
		}
		for oi, o in fp.outs {
			src := lo.answers[oi]
			dst := answers[oi]
			if o.op == .top {
				unsafe {
					mut dl := &int(dst.lens.data)
					dl[gi] = src.lens[x]
				}
				for q in 0 .. src.lens[x] {
					if src.flt {
						unsafe {
							mut df := &f64(dst.flts.data)
							df[gi * o.take + q] = src.flts[x * o.take + q]
						}
					} else {
						unsafe {
							mut di := &i64(dst.ints.data)
							di[gi * o.take + q] = src.ints[x * o.take + q]
						}
					}
				}
			} else if src.flts.len > 0 {
				unsafe {
					mut df := &f64(dst.flts.data)
					df[gi] = src.flts[x]
				}
			} else if src.ints.len > 0 {
				unsafe {
					mut di := &i64(dst.ints.data)
					di[gi] = src.ints[x]
				}
			}
			if src.nul.len > 0 {
				unsafe {
					mut dn := &bool(dst.nul.data)
					dn[gi] = src.nul[x]
				}
			}
		}
	}
}

// fa_part_scatter_rec is fa_part_scatter for records (fa_irun_fold_rec): one record a group gives
// its first row, its count and its float fold (a mean: the sum over the count); the int sums are
// none (one float column).
@[direct_array_access]
fn fa_part_scatter_rec(fp &FaPlan, lo &FaLocal, rk []int, first &int, counts &int, answers []&FaAnswer) {
	mut oi_f := 0
	for oi, o in fp.outs {
		if o.op in [.sum, .mean] {
			oi_f = oi
		}
	}
	mean := fp.outs[oi_f].op == .mean
	n := lo.g.n
	unsafe {
		pr := &int(rk.data)
		rf := &FaRec(lo.recs.data)
		mut df := &f64(answers[oi_f].flts.data)
		for x in 0 .. n {
			gi := pr[x]
			r := rf[x]
			first[gi] = int(r.first)
			counts[gi] = int(r.cnt)
			df[gi] = if mean { r.sum / f64(r.cnt) } else { r.sum }
		}
	}
}

// fa_part_groups answers the groups and folded outputs by the partitioned pass on t workers, or
// none when a partition bails.
fn fa_part_groups(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int) ?(FaGroups, []&FaAnswer) {
	nch := l.chunks.len
	total := l.len()
	np := t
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
	mut locs := []&FaLocal{}
	if fp.irun_np > 1 {
		// a one-part text key listed by hash partition with its read cells (fa_intern_runs, the
		// interpreted path): each partition's walk codes its strings and folds its groups from the
		// run, so no row is hashed, listed or gathered again, and no array per row is needed
		mut cols := []&cx.Column{}
		mut dicts := []&cx.Column{}
		if !fp.pack {
			cols, dicts = fa_text_cols(l, fp.parts[0])
		}
		if fp.irun_np > t {
			// several partitions a worker (fa_part_fan): each worker folds its share in turn
			mut spans := [][]&FaLocal{len: t, init: []&FaLocal{}}
			fw_run_part(t, fn [l, fp, cols, dicts, t, mut spans] (wk int) {
				spans[wk] = fa_irun_fold_span(l, fp, cols, dicts, fp.irun_np * wk / t, fp.irun_np * (wk + 1) / t)
			})
			for part in spans {
				locs << part
			}
		} else {
			locs = []&FaLocal{len: fp.irun_np, init: unsafe { nil }}
			fw_run_part(fp.irun_np, fn [l, fp, cols, dicts, mut locs] (pp int) {
				mut tab := []FaRec{}
				locs[pp] = fa_irun_fold(l, fp, cols, dicts, fa_irun_segs(fp, pp), mut tab)
			})
		}
		g_fa_part_intern_runs++
	} else if fp.ipart_np > 1 {
		// a one-part text key interned on the workers: the intern's partitions are the groups'
		// partitions and a row's local code its group (fa_intern_part), so no row is hashed or
		// listed again, and no array per row is needed
		locs = []&FaLocal{len: fp.ipart_np, init: unsafe { nil }}
		fw_run_part(fp.ipart_np, fn [l, p, fp, mut locs] (pp int) {
			locs[pp] = fa_part_fold(l, p, fp, []int{}, fp.ipart_off[pp], fp.ipart_off[pp + 1])
		})
		g_fa_part_intern_runs++
	} else {
		// each row's partition, and each range's rows per partition
		prow := []u8{len: total}
		pr := unsafe { &u8(prow.data) }
		prows := []int{len: total}
		rp := unsafe { &int(prows.data) }
		mut cnts := [][]int{}
		if t == 1 {
			cnts << fa_part_of(l, fp, 0, nch, 0, np, pr)
		} else {
			cnts = [][]int{len: t}
			fw_run_part(t, fn [l, fp, los, his, row0s, np, pr, mut cnts] (w int) {
				cnts[w] = fa_part_of(l, fp, los[w], his[w], row0s[w], np, pr)
			})
		}
		// the partitions' row lists: partition-major, the ranges in order within it
		mut poff := []int{len: np + 1}
		mut starts := [][]int{len: t, init: []int{len: np}}
		mut at := 0
		for pp in 0 .. np {
			poff[pp] = at
			for w in 0 .. t {
				starts[w][pp] = at
				at += cnts[w][pp]
			}
		}
		poff[np] = at
		if t == 1 {
			fa_part_list(0, total, starts[0], pr, rp)
		} else {
			fw_run_part(t, fn [row0s, nrows, starts, pr, rp] (w int) {
				fa_part_list(row0s[w], nrows[w], starts[w], pr, rp)
			})
		}
		// each partition's groups, folded
		if np == 1 {
			locs << fa_part_fold(l, p, fp, prows, -1, 0)
		} else {
			locs = []&FaLocal{len: np, init: unsafe { nil }}
			fw_run_part(np, fn [l, p, fp, prows, poff, mut locs] (pp int) {
				locs[pp] = fa_part_fold(l, p, fp, prows[poff[pp]..poff[pp + 1]], -1, 0)
			})
		}
	}
	return fa_part_merge(fp, locs, total, t)
}

// fa_part_merge answers the groups of partitions `locs` (each its own groups, folded) over `total`
// rows on t workers: each group's rank by its first row, its first row, count, int sums and outputs
// written there — fa_part_groups' second half, and fa_drun_groups' (fused_agg_drun.v).
fn fa_part_merge(fp &FaPlan, locs []&FaLocal, total int, t int) ?(FaGroups, []&FaAnswer) {
	g_fa_ph[3] = time.sys_mono_now()
	for lo in locs {
		if lo.bail {
			return none
		}
	}
	// the global order: a group's rank is the count of groups, over every partition, whose first
	// row comes before its own. One bit a row marks the rows that open a group (each worker sets
	// the bits of its own words), a word's base is the count of bits before it, and a group's rank
	// is its word's base plus the bits below its own: a step a group and an eighth of a byte a row
	// (cx-core-code#169: one cursor per other partition took a step per group and other partition,
	// measure/native-epic-2-65 q10; the byte marks and int ranks before that, 9 bytes a row)
	mut n := 0
	for lo in locs {
		n += lo.g.n
	}
	nw := (total + 63) / 64
	mut bits := []u64{len: nw}
	mut base := []int{cap: nw}
	unsafe {
		base.len = nw
	}
	bp := unsafe { &u64(bits.data) }
	wb := unsafe { &int(base.data) }
	tw := if t > nw { nw } else { t }
	if tw <= 1 {
		fa_part_bits(locs, 0, nw, bp)
		fa_part_base(0, nw, bp, wb)
	} else {
		fw_run_part(tw, fn [locs, nw, tw, bp] (w int) {
			fa_part_bits(locs, nw * w / tw, nw * (w + 1) / tw, bp)
		})
		mut cs := []int{len: tw}
		fw_run_part(tw, fn [nw, tw, bp, wb, mut cs] (w int) {
			cs[w] = fa_part_base(nw * w / tw, nw * (w + 1) / tw, bp, wb)
		})
		mut off := 0
		for w in 0 .. tw {
			if off > 0 {
				for x in nw * w / tw .. nw * (w + 1) / tw {
					unsafe {
						wb[x] += off
					}
				}
			}
			off += cs[w]
		}
	}
	mut rks := [][]int{}
	nl := locs.len
	if nl == 1 {
		rks << fa_part_rank_of(locs[0], bp, wb)
	} else if nl > t {
		mut spans := [][][]int{len: t}
		fw_run_part(t, fn [locs, nl, t, bp, wb, mut spans] (wk int) {
			spans[wk] = fa_part_rank_span(locs, nl * wk / t, nl * (wk + 1) / t, bp, wb)
		})
		for part in spans {
			rks << part
		}
	} else {
		rks = [][]int{len: nl}
		fw_run_part(nl, fn [locs, bp, wb, mut rks] (pp int) {
			rks[pp] = fa_part_rank_of(locs[pp], bp, wb)
		})
	}
	g_fa_part_rank_steps += u64(n)
	mut g := FaGroups{
		n:      n
		first:  []int{len: n}
		counts: []int{len: n}
		isum:   []i64{len: n * fp.cols.len}
	}
	g_fa_ph[4] = time.sys_mono_now()
	answers := fa_answers(fp, n)
	gf := unsafe { &int(g.first.data) }
	gc := unsafe { &int(g.counts.data) }
	gs := unsafe { &i64(g.isum.data) }
	if nl == 1 {
		fa_part_scatter(fp, locs[0], rks[0], gf, gc, gs, answers)
	} else if nl > t {
		fw_run_part(t, fn [fp, locs, rks, nl, t, gf, gc, gs, answers] (wk int) {
			fa_part_scatter_span(fp, locs, rks, nl * wk / t, nl * (wk + 1) / t, gf, gc, gs, answers)
		})
	} else {
		fw_run_part(nl, fn [fp, locs, rks, gf, gc, gs, answers] (pp int) {
			fa_part_scatter(fp, locs[pp], rks[pp], gf, gc, gs, answers)
		})
	}
	g_fa_ph[5] = time.sys_mono_now()
	return g, answers
}
