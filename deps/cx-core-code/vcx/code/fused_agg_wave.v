@[has_globals]
module code

import math
import os
import time
import cx

// fused_agg_wave.v — https://github.com/cx-home/cx-core-code/issues/270 (design-core270a's design, section 3 (2), slice
// 4): one fold by code for every key whose codes fit an array (at most 2^fa_drun_bits), few groups or
// many, any worker count — the fold in waves.
//
// RULING SUM-270 (a) fixes the order of a group's float fold, so two workers' partial sums cannot be
// added. The routes before met that by writing every cell to new memory by group or code range and
// folding it in a second pass: the segment route's lays (H2O g1q4), the fold by code's 12-byte-a-row
// list of every row (g1q5, fused_agg_drun.v: 120 MB of fresh pages for 1e7 rows). Here the workers
// stay inside one pass (one fw_run) and the column crosses memory once:
//
// - A wave is w chunks (w the workers). Step P: a worker claims a chunk, computes each row's code and
//   partitions the chunk into its slot of a reused ring by owner range (the code space cut into at
//   least 4w ranges), counted then written inside the chunk: each row's code, its row in the chunk,
//   each int column's cell at its stored width and each float column's cell (slice 4b, design
//   comment 7352182973: step P folds nothing — no worker's by-code arrays).
// - Step F: a worker claims an owner range and folds its entries from the wave's slots in chunk
//   order — so in row order — into the range's own arrays: a code the range has not seen opens the
//   range's next group (so its groups open in first-row order) with that first row; then the
//   count, each int column's sum, a float's mean (the left fold) or SUM-270 (a)'s blocks of 65,536
//   of the group's own items (FBlockSums' rule), all by the range's group.
// - After the last wave, step G: a worker claims an owner range and hands its groups (already in
//   first-row order: no sort, no join over workers) to fa_part_merge, which ranks them by their
//   first rows, so the answer is the walker's bytes.
//
// Claims and the steps' edges are atomic counters (a barrier is a count of arrivals); the ring is
// allocated once (w slots of a chunk's rows) and reused by every wave; a worker allocates nothing in
// a row loop. A key of few groups keeps the segment route (design slice 4a).
// Taken only when every output is the key, the count, or a [$sum] / [$math:mean] (no :skip) of a
// float column or of an int column only summed or averaged, and no read column has null cells; a
// float's first N in an order (a top-N), median and distinct keep today's routes. An int cell past
// ±fa_drun_abs leaves the grouping to them (g_fa_wave_bails). CX_FUSED_WAVES=0 (fa_wave_env_off) or
// g_fa_wave_off (a test's): today's routes, as before.
//
// Slice 5 (design-core270f, DESIGN comment 7367285110 section 4; state/design270/P5-brief.txt): a
// [$math:correlation] of two columns, each float or an int column read by correlations only, folds
// in two passes. Pass 1 the means: the walker's mean is the left fold over the count — of an int
// column, cells within ±fa_drun_abs, an exact int sum in any order; of a float column, its left fold
// in row order. When every correlated column is int and the codes are at most fa_wave_own1_max,
// pass 1 runs in the workers' own by-code arrays (a count and a sum a code, chunks claimed from a
// counter, no ring, no step edges), then the owner ranges add the workers' arrays and take each
// code's mean. Else pass 1 is a run of the waves (the counts, the int sums, a float's left fold),
// then each range's means by code. Pass 2 the co-moments, in row order through the ring: step F
// (after the range's groups are opened, or with pass 1's groups) takes each entry's dx = x - mx and
// dy = y - my and adds dx * dy, dx * dx, dy * dy to its group's — the expression shapes of
// fa_fold_range's .corr arm (arm64 clang contracts a * b + c inside one expression), so the bits are
// the walker's; step G answers cov / sqrt(vx * vy).

__global (
	// g_fa_wave_runs: the groupings folded in waves (a test reads it); g_fa_wave_bails: those left
	// to today's routes by an int cell past ±fa_drun_abs
	g_fa_wave_runs  u64
	g_fa_wave_bails u64
	g_fa_wave_off   bool
	// slice 4b (design comment 7352182973): every cell goes through the ring to its owner range —
	// g_fa_wave_wcode counts a worker's by-code arrays made (none), g_fa_wave_gsort the sorts in
	// step G (none), g_fa_wave_few the groupings of the few-group shape folded in waves (none)
	g_fa_wave_wcode u64
	g_fa_wave_gsort u64
	g_fa_wave_few   u64
	// slice 5 (design-core270f, comment 7367285110 section 4): g_fa_wave_corr counts the groupings
	// with a [$math:correlation] folded in waves, g_fa_wave_own1 those whose pass 1 (the means' exact
	// int sums) ran in the workers' own by-code arrays
	g_fa_wave_corr  u64
	g_fa_wave_own1  u64
)

const fa_wave_env_off = os.getenv('CX_FUSED_WAVES') == '0'

// fa_wave_stats: CX_FA_WAVE_STATS=1 writes one stderr line a grouping folded in waves (a measurement
// reads it): the counters, the shape, and each step's wall per worker (the most over the workers,
// ms): P, F, the edges' waits, G, then fa_part_merge
const fa_wave_stats = os.getenv('CX_FA_WAVE_STATS') == '1'

// fa_wave_own1_max — slice 5: pass 1 of a correlation of int columns runs in the workers' own by-code
// arrays when the codes are at most this many (design comment 7367285110 section 4)
const fa_wave_own1_max = 65536

// fa_wave_est_rows — slice 5 (pc270-p5b): the rows a correlation's grouping that folds in waves
// reads to judge its groups many (fwv_many). A load's first chunk is its first piece
// (fused_load_first_piece, 256 KB): about 5,000 rows of H2O G1's width, where g1q9's 10,000
// (id2, id4) groups open about 3,900, under fa_part_min_groups — fa_part_estimate, which reads
// the first chunk only, sent g1q9 to the segment route (fa_scan + fa_place).
const fa_wave_est_rows = 4 * fa_part_min_groups

// fwv_many answers whether the first fa_wave_est_rows rows of `l` (whole chunks, at least the
// first) open more than `lim` groups of the packed key `fp` — fa_part_estimate's count over more
// than the first chunk.
fn fwv_many(l &cx.ShapedRecordList, fp &FaPlan, lim int) bool {
	k := fp.kk()
	mut t := fa_table(k)
	mut seen := 0
	for c in 0 .. l.chunks.len {
		ch := l.chunks[c]
		mut codes := []i64{len: ch.rows * k}
		fa_codes(ch, fp, l.starts[c], mut codes)
		for i in 0 .. ch.rows {
			_, _ := t.find(codes, i * k)
			if t.n > lim {
				return true
			}
		}
		seen += ch.rows
		if seen >= fa_wave_est_rows {
			break
		}
	}
	return false
}

// fwv_corr_only reports whether every aggregate that reads column `ci` is a correlation.
fn fwv_corr_only(fp &FaPlan, ci int) bool {
	for o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] {
			continue
		}
		if o.col == ci || (o.op == .corr && o.col2 == ci) {
			if o.op != .corr {
				return false
			}
		}
	}
	return true
}

// fa_wave_on reports whether the fold in waves may be tried at all (the switch).
fn fa_wave_on() bool {
	return !fa_wave_env_off && !g_fa_wave_off
}

// fa_wave_shape reports whether plan `fp`'s outputs and read columns fold in waves (its key aside).
fn fa_wave_shape(fp &FaPlan) bool {
	if !fa_wave_on() || fp.having.len != 0 {
		return false
	}
	for ci in 0 .. fp.cols.len {
		if fp.nul[ci] {
			return false
		}
		// an int column folds per range when only summed or averaged, or (slice 5) when only
		// correlations read it
		if !fp.flt[ci] && (!fp.isum[ci] || fp.lay[ci]) && !fwv_corr_only(fp, ci) {
			return false
		}
	}
	// slice 5: a correlation, and an arith output beside one (g1q9's [* $c $c])
	has_corr := fp.outs.any(it.op == .corr)
	for o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count, .alias, .corr] || (o.op == .arith && has_corr) {
			continue
		}
		if o.op !in [.sum, .mean] || o.skip {
			return false
		}
	}
	return true
}

// fa_wave_ok reports whether a packed key's plan folds in waves.
fn fa_wave_ok(fp &FaPlan) bool {
	return fp.pack && fp.pbits >= 1 && fp.pbits <= fa_drun_bits && fa_wave_shape(fp)
}

// fa_wave_bar is a step's edge: the caller arrives and waits until `target` arrivals (k times the
// workers at the k-th edge) are counted.
fn fa_wave_bar(pa &u32, target u32) {
	C.atomic_fetch_add_u32(pa, 1)
	mut spins := 0
	for C.atomic_load_u32(pa) < target {
		spins++
		if spins > 64 {
			C.sched_yield()
		}
	}
}

// FaWaveRing is the wave's slots: slot j holds chunk (wave start + j)'s rows, grouped by owner range
// (range r's entries soff[j*(np+1)+r] .. soff[j*(np+1)+r+1], absolute in the slot arrays, slot j's
// from j * chunk_rows_max): the code, the row in the chunk (off), each int column's cell at the
// chunk's width (ib[k]: slot j's 8 * chunk_rows_max bytes from j * 8 * chunk_rows_max, iw[j*ni+k]
// bytes a cell, so slots of different widths never overlap) and each float column's cell; row0[j]
// is the slot's chunk's first row.
struct FaWaveRing {
mut:
	code []u32
	off  []u16
	ib   [][]u8
	iw   []int
	flt  [][]f64
	soff []int
	row0 []int
}

// fwv_scatter_* write a chunk's int cells at their width to their entries `pat[i]` in the slot.
@[direct_array_access]
fn fwv_scatter_1(src &i8, dst &i8, pat &int, rows int) {
	for i in 0 .. rows {
		unsafe {
			dst[pat[i]] = src[i]
		}
	}
}

@[direct_array_access]
fn fwv_scatter_2(src &i16, dst &i16, pat &int, rows int) {
	for i in 0 .. rows {
		unsafe {
			dst[pat[i]] = src[i]
		}
	}
}

@[direct_array_access]
fn fwv_scatter_4(src &i32, dst &i32, pat &int, rows int) {
	for i in 0 .. rows {
		unsafe {
			dst[pat[i]] = src[i]
		}
	}
}

@[direct_array_access]
fn fwv_scatter_8(src &i64, dst &i64, pat &int, rows int) {
	for i in 0 .. rows {
		unsafe {
			dst[pat[i]] = src[i]
		}
	}
}

@[direct_array_access]
fn fwv_scatter_f(src &f64, dst &f64, pat &int, rows int) {
	for i in 0 .. rows {
		unsafe {
			dst[pat[i]] = src[i]
		}
	}
}

// fwv_fold_* add n int cells (at their width) to their groups' sums: entry e's group gx[e], the sum
// at gx[e] * nc + ci.
@[direct_array_access]
fn fwv_fold_1(src &i8, gx &int, n int, ps &i64, nc int, ci int) {
	for e in 0 .. n {
		unsafe {
			ps[gx[e] * nc + ci] += i64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_fold_2(src &i16, gx &int, n int, ps &i64, nc int, ci int) {
	for e in 0 .. n {
		unsafe {
			ps[gx[e] * nc + ci] += i64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_fold_4(src &i32, gx &int, n int, ps &i64, nc int, ci int) {
	for e in 0 .. n {
		unsafe {
			ps[gx[e] * nc + ci] += i64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_fold_8(src &i64, gx &int, n int, ps &i64, nc int, ci int) {
	for e in 0 .. n {
		unsafe {
			ps[gx[e] * nc + ci] += src[e]
		}
	}
}

// fwv_int_in reports whether every cell of int column `c` (rows cells) lies within ±fa_drun_abs —
// the sums stay exact and a mean's prefix within ±2^53 over 2^31 rows: a plain int column of 1 or 2
// bytes a cell always, else each cell.
fn fwv_int_in(c &cx.Column, rows int) bool {
	w := c.width()
	if c.kind() == .integer && (w == 1 || w == 2) {
		return true
	}
	for i in 0 .. rows {
		v := c.int_value(i)
		if v > fa_drun_abs || v < -fa_drun_abs {
			return false
		}
	}
	return true
}

// fa_wave_p is step P over chunk `chi` into ring slot `j`: each row's code, row, int cells (at the
// chunk's width) and float cells written to the slot by owner range, in row order within a range.
// False: an int cell past ±fa_drun_abs.
fn fa_wave_p(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, icols []int, fcols []int, chi int, j int, np int, sh u32, ring &FaWaveRing, mut codes []i64, mut at []int, mut rcnt []int) bool {
	ni := icols.len
	ch := l.chunks[chi]
	row0 := l.starts[chi]
	rows := ch.rows
	crm := cx.chunk_rows_max
	// the int columns first: a cell past the bound leaves before the slot is written
	for k in 0 .. ni {
		rc := ch.col(p.exprs[fp.cols[icols[k]]].field)
		if !fwv_int_in(rc, rows) {
			return false
		}
	}
	fa_pack_codes(ch, fp, row0, mut codes)
	pcode := unsafe { &i64(codes.data) }
	prc := unsafe { &int(rcnt.data) }
	for r in 0 .. np {
		unsafe {
			prc[r] = 0
		}
	}
	for i in 0 .. rows {
		unsafe {
			prc[pcode[i] >> sh]++
		}
	}
	// the slot's range offsets (absolute in the ring), then each row's entry in its range, in row order
	base := j * crm
	so := j * (np + 1)
	psoff := unsafe { &int(ring.soff.data) }
	mut acc := base
	for r in 0 .. np {
		unsafe {
			psoff[so + r] = acc
			acc += prc[r]
			prc[r] = psoff[so + r]
		}
	}
	unsafe {
		psoff[so + np] = acc
		(&int(ring.row0.data))[j] = row0
	}
	pat := unsafe { &int(at.data) }
	pr := unsafe { &u32(ring.code.data) }
	po := unsafe { &u16(ring.off.data) }
	for i in 0 .. rows {
		c := unsafe { pcode[i] }
		unsafe {
			r := int(c >> sh)
			e := prc[r]
			prc[r] = e + 1
			pat[i] = e - base
			pr[e] = u32(c)
			po[e] = u16(i)
		}
	}
	piw := unsafe { &int(ring.iw.data) }
	for k in 0 .. ni {
		rc := ch.col(p.exprs[fp.cols[icols[k]]].field)
		w := rc.width()
		// slot j's int cells: 8 * crm bytes from j * 8 * crm, at the chunk's width
		pb := unsafe { &u8(ring.ib[k].data) + j * crm * 8 }
		src := rc.values_ptr()
		if rc.kind() == .integer && w in [1, 2, 4, 8] && !isnil(src) {
			unsafe {
				piw[j * ni + k] = w
			}
			match w {
				1 { fwv_scatter_1(unsafe { &i8(src) }, unsafe { &i8(pb) }, pat, rows) }
				2 { fwv_scatter_2(unsafe { &i16(src) }, unsafe { &i16(pb) }, pat, rows) }
				4 { fwv_scatter_4(unsafe { &i32(src) }, unsafe { &i32(pb) }, pat, rows) }
				else { fwv_scatter_8(unsafe { &i64(src) }, unsafe { &i64(pb) }, pat, rows) }
			}
		} else {
			unsafe {
				piw[j * ni + k] = 8
			}
			pd := unsafe { &i64(pb) }
			for i in 0 .. rows {
				unsafe {
					pd[pat[i]] = rc.int_value(i)
				}
			}
		}
	}
	for k, ci in fcols {
		rc := ch.col(p.exprs[fp.cols[ci]].field)
		pf := unsafe { &f64(ring.flt[k].data) + base }
		src := rc.values_ptr()
		if rc.kind() == .float64 && !isnil(src) {
			fwv_scatter_f(unsafe { &f64(src) }, pf, pat, rows)
		} else {
			for i in 0 .. rows {
				unsafe {
					pf[pat[i]] = rc.float_value(i)
				}
			}
		}
	}
	return true
}

// FaWaveOwn is the owner ranges' own arrays, each indexed by a range's group slot (range r's groups
// at c0 .. c0 + ng[r], c0 = r << sh, in first-row order): gid by code (the slot plus one; 0: not
// seen), the groups' first rows, counts, int sums (slot * nc + read column), and per float column a
// mean's left fold (ms) and a sum's SUM-270 (a) blocks (fb), each only when an output needs it.
struct FaWaveOwn {
mut:
	gid    []u32
	ng     []int
	first  []int
	cnt    []int
	isum   []i64
	need_m []bool
	need_s []bool
	ms     [][]f64
	fb     []FBlockSums
	// slice 5: the correlations (output indices), their read columns' means by code (mcols: read
	// column indices; mx[m][code]) and per correlation its co-moments by the range's group slot
	corr  []int
	mcols []int
	mflt  []bool // per mcol: a float column (its index in fcols at mk), else int (its index in icols)
	mk    []int
	cm1   []int // per correlation: its two columns' indices in mcols
	cm2   []int
	mx    [][]f64
	cov   [][]f64
	vx    [][]f64
	vy    [][]f64
}

// fa_wave_f is step F over owner range `r` (codes from c0): the wave's `nj` slots' entries of the
// range, in chunk order, folded into the range's groups; gx is the worker's scratch (an entry's
// group slot).
fn fa_wave_f(ring &FaWaveRing, own &FaWaveOwn, icols []int, nf int, nc int, r int, c0 int, nj int, np int, mut gx []int) {
	ni := icols.len
	psoff := unsafe { &int(ring.soff.data) }
	pr := unsafe { &u32(ring.code.data) }
	po := unsafe { &u16(ring.off.data) }
	prow0 := unsafe { &int(ring.row0.data) }
	piw := unsafe { &int(ring.iw.data) }
	pgid := unsafe { &u32(own.gid.data) }
	pfirst := unsafe { &int(own.first.data) }
	pcnt := unsafe { &int(own.cnt.data) }
	ps := unsafe { &i64(own.isum.data) }
	pgx := unsafe { &int(gx.data) }
	mut ng := own.ng[r]
	crm := cx.chunk_rows_max
	for j in 0 .. nj {
		so := j * (np + 1)
		e0 := unsafe { psoff[so + r] }
		e1 := unsafe { psoff[so + r + 1] }
		n := e1 - e0
		if n == 0 {
			continue
		}
		row0 := unsafe { prow0[j] }
		// each entry's group: a code the range has not seen opens its next group, at its row
		for e in e0 .. e1 {
			unsafe {
				c := int(pr[e])
				mut gi := int(pgid[c])
				if gi == 0 {
					gi = c0 + ng + 1
					ng++
					pgid[c] = u32(gi)
					pfirst[gi - 1] = row0 + int(po[e])
				}
				pcnt[gi - 1]++
				pgx[e - e0] = gi - 1
			}
		}
		for k in 0 .. ni {
			w := unsafe { piw[j * ni + k] }
			pb := unsafe { &u8(ring.ib[k].data) + j * crm * 8 + (e0 - j * crm) * w }
			match w {
				1 { fwv_fold_1(unsafe { &i8(pb) }, pgx, n, ps, nc, icols[k]) }
				2 { fwv_fold_2(unsafe { &i16(pb) }, pgx, n, ps, nc, icols[k]) }
				4 { fwv_fold_4(unsafe { &i32(pb) }, pgx, n, ps, nc, icols[k]) }
				else { fwv_fold_8(unsafe { &i64(pb) }, pgx, n, ps, nc, icols[k]) }
			}
		}
		for k in 0 .. nf {
			pf := unsafe { &f64(ring.flt[k].data) + e0 }
			if own.need_m[k] {
				pm := unsafe { &f64(own.ms[k].data) }
				for e in 0 .. n {
					unsafe {
						pm[pgx[e]] += pf[e]
					}
				}
			}
			if own.need_s[k] {
				// FBlockSums.add's rule, inline: a block of 65,536 of the group's items closes into tot
				pb := unsafe { &f64(own.fb[k].blk.data) }
				pt := unsafe { &f64(own.fb[k].tot.data) }
				pn := unsafe { &int(own.fb[k].n.data) }
				for e in 0 .. n {
					unsafe {
						g := pgx[e]
						c := pn[g]
						if c != 0 && c % sum_block_rows == 0 {
							pt[g] += pb[g]
							pb[g] = 0.0
						}
						pb[g] += pf[e]
						pn[g] = c + 1
					}
				}
			}
		}
	}
	unsafe {
		(&int(own.ng.data))[r] = ng
	}
}

// fwv_sum_* add a chunk's int cells (at their width) to their codes' sums: row i's code pc[i].
@[direct_array_access]
fn fwv_sum_1(src &i8, pc &i64, rows int, ps &i64) {
	for i in 0 .. rows {
		unsafe {
			ps[pc[i]] += i64(src[i])
		}
	}
}

@[direct_array_access]
fn fwv_sum_2(src &i16, pc &i64, rows int, ps &i64) {
	for i in 0 .. rows {
		unsafe {
			ps[pc[i]] += i64(src[i])
		}
	}
}

@[direct_array_access]
fn fwv_sum_4(src &i32, pc &i64, rows int, ps &i64) {
	for i in 0 .. rows {
		unsafe {
			ps[pc[i]] += i64(src[i])
		}
	}
}

@[direct_array_access]
fn fwv_sum_8(src &i64, pc &i64, rows int, ps &i64) {
	for i in 0 .. rows {
		unsafe {
			ps[pc[i]] += src[i]
		}
	}
}

// fwv_load_* write n int cells (at their width) as f64 to dst.
@[direct_array_access]
fn fwv_load_1(src &i8, dst &f64, n int) {
	for e in 0 .. n {
		unsafe {
			dst[e] = f64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_load_2(src &i16, dst &f64, n int) {
	for e in 0 .. n {
		unsafe {
			dst[e] = f64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_load_4(src &i32, dst &f64, n int) {
	for e in 0 .. n {
		unsafe {
			dst[e] = f64(src[e])
		}
	}
}

@[direct_array_access]
fn fwv_load_8(src &i64, dst &f64, n int) {
	for e in 0 .. n {
		unsafe {
			dst[e] = f64(src[e])
		}
	}
}

// fa_wave_own1_chunk is slice 5's pass 1 over chunk `chi` in the worker's own by-code arrays
// (w1[b]: the count a code, w1[b + 1 + m]: mcol m's int sum a code). False: an int cell past
// ±fa_drun_abs.
fn fa_wave_own1_chunk(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, mcols []int, chi int, w1 [][]i64, b int, mut codes []i64) bool {
	ch := l.chunks[chi]
	rows := ch.rows
	for ci in mcols {
		if !fwv_int_in(ch.col(p.exprs[fp.cols[ci]].field), rows) {
			return false
		}
	}
	fa_pack_codes(ch, fp, l.starts[chi], mut codes)
	pcode := unsafe { &i64(codes.data) }
	pn := unsafe { &i64(w1[b].data) }
	for i in 0 .. rows {
		unsafe {
			pn[pcode[i]]++
		}
	}
	for m, ci in mcols {
		rc := ch.col(p.exprs[fp.cols[ci]].field)
		ps := unsafe { &i64(w1[b + 1 + m].data) }
		w := rc.width()
		src := rc.values_ptr()
		if rc.kind() == .integer && w in [1, 2, 4, 8] && !isnil(src) {
			match w {
				1 { fwv_sum_1(unsafe { &i8(src) }, pcode, rows, ps) }
				2 { fwv_sum_2(unsafe { &i16(src) }, pcode, rows, ps) }
				4 { fwv_sum_4(unsafe { &i32(src) }, pcode, rows, ps) }
				else { fwv_sum_8(unsafe { &i64(src) }, pcode, rows, ps) }
			}
		} else {
			for i in 0 .. rows {
				unsafe {
					ps[pcode[i]] += rc.int_value(i)
				}
			}
		}
	}
	return true
}

// fa_wave_own1_mean adds the w workers' pass-1 arrays for codes [c0, c1) and writes each seen code's
// means: the exact int sum over the count (the walker's left fold of the cells as f64 is that sum
// while every prefix is within ±2^53).
fn fa_wave_own1_mean(own &FaWaveOwn, w1 [][]i64, w int, c0 int, c1 int) {
	nm := own.mcols.len
	for c in c0 .. c1 {
		mut n := i64(0)
		for i in 0 .. w {
			n += unsafe { (&i64(w1[i * (1 + nm)].data))[c] }
		}
		if n == 0 {
			continue
		}
		for m in 0 .. nm {
			mut s := i64(0)
			for i in 0 .. w {
				s += unsafe { (&i64(w1[i * (1 + nm) + 1 + m].data))[c] }
			}
			unsafe {
				(&f64(own.mx[m].data))[c] = f64(s) / f64(n)
			}
		}
	}
}

// fa_wave_means is slice 5's means after a pass 1 of the waves, for codes [c0, c1): each seen code's
// group slot's left fold (a float column's) or int sum, over its count.
fn fa_wave_means(own &FaWaveOwn, nc int, c0 int, c1 int) {
	pgid := unsafe { &u32(own.gid.data) }
	for c in c0 .. c1 {
		gi := int(unsafe { pgid[c] })
		if gi == 0 {
			continue
		}
		y := gi - 1
		n := f64(own.cnt[y])
		for m, ci in own.mcols {
			v := if own.mflt[m] { own.ms[own.mk[m]][y] / n } else { f64(own.isum[y * nc + ci]) / n }
			unsafe {
				(&f64(own.mx[m].data))[c] = v
			}
		}
	}
}

// fa_wave_c is slice 5's pass 2 over owner range `r`: the wave's `nj` slots' entries of the range, in
// chunk order (so each group's in row order), add their co-moments to their groups' (the range's
// groups opened already: gid by code) with fa_fold_range's .corr shapes; xs is the worker's scratch
// (each correlated column's cells of a slot's range as f64).
fn fa_wave_c(ring &FaWaveRing, own &FaWaveOwn, ni int, r int, nj int, np int, mut xs [][]f64) {
	psoff := unsafe { &int(ring.soff.data) }
	pr := unsafe { &u32(ring.code.data) }
	piw := unsafe { &int(ring.iw.data) }
	pgid := unsafe { &u32(own.gid.data) }
	crm := cx.chunk_rows_max
	nm := own.mcols.len
	for j in 0 .. nj {
		so := j * (np + 1)
		e0 := unsafe { psoff[so + r] }
		e1 := unsafe { psoff[so + r + 1] }
		n := e1 - e0
		if n == 0 {
			continue
		}
		for m in 0 .. nm {
			k := own.mk[m]
			px := unsafe { &f64(xs[m].data) }
			if own.mflt[m] {
				pf := unsafe { &f64(ring.flt[k].data) + e0 }
				for e in 0 .. n {
					unsafe {
						px[e] = pf[e]
					}
				}
			} else {
				w := unsafe { piw[j * ni + k] }
				pb := unsafe { &u8(ring.ib[k].data) + j * crm * 8 + (e0 - j * crm) * w }
				match w {
					1 { fwv_load_1(unsafe { &i8(pb) }, px, n) }
					2 { fwv_load_2(unsafe { &i16(pb) }, px, n) }
					4 { fwv_load_4(unsafe { &i32(pb) }, px, n) }
					else { fwv_load_8(unsafe { &i64(pb) }, px, n) }
				}
			}
		}
		for q in 0 .. own.corr.len {
			px := unsafe { &f64(xs[own.cm1[q]].data) }
			py := unsafe { &f64(xs[own.cm2[q]].data) }
			pmx := unsafe { &f64(own.mx[own.cm1[q]].data) }
			pmy := unsafe { &f64(own.mx[own.cm2[q]].data) }
			pcov := unsafe { &f64(own.cov[q].data) }
			pvx := unsafe { &f64(own.vx[q].data) }
			pvy := unsafe { &f64(own.vy[q].data) }
			for e in 0 .. n {
				unsafe {
					c := int(pr[e0 + e])
					g := int(pgid[c]) - 1
					dx := px[e] - pmx[c]
					dy := py[e] - pmy[c]
					pcov[g] += dx * dy
					pvx[g] += dx * dx
					pvy[g] += dy * dy
				}
			}
		}
	}
}

// fa_wave_fold is step G over owner range `r` (group slots from c0): its groups, already in first-row
// order, with their first rows, counts and int sums as the range folded them (views, no copy), its
// float outputs read from the range's folds; the rest folded by fa_fold_range.
fn fa_wave_fold(fp &FaPlan, own &FaWaveOwn, icols []int, fcols []int, r int, c0 int) &FaLocal {
	nc := fp.cols.len
	n := own.ng[r]
	mut lo := &FaLocal{}
	mut g := FaGroups{
		n:      n
		first:  own.first[c0..c0 + n]
		counts: own.cnt[c0..c0 + n]
		isum:   own.isum[c0 * nc..(c0 + n) * nc]
		inn:    []int{len: n * nc}
	}
	for gi in 0 .. n {
		for ci in icols {
			g.inn[gi * nc + ci] = g.counts[gi]
		}
	}
	answers := fa_answers(fp, g.n)
	mut done := []bool{len: fp.outs.len}
	for oi, o in fp.outs {
		if o.op !in [.sum, .mean] || !fp.flt[o.col] {
			continue
		}
		k := fcols.index(o.col)
		mut a := answers[oi]
		if o.op == .mean {
			// the layout's mean: the left fold of the group's cells in row order, over its count
			for gi in 0 .. n {
				a.flts[gi] = own.ms[k][c0 + gi] / f64(g.counts[gi])
			}
		} else {
			for gi in 0 .. n {
				a.flts[gi] = own.fb[k].sum(c0 + gi)
			}
		}
		done[oi] = true
	}
	// slice 5: a correlation from the range's co-moments, fa_fold_range's answer shape
	for q, oi in own.corr {
		mut a := answers[oi]
		for gi in 0 .. n {
			y := c0 + gi
			a.flts[gi] = own.cov[q][y] / math.sqrt(own.vx[q][y] * own.vy[q][y])
		}
		done[oi] = true
	}
	mut lays := []&FaLayout{cap: nc}
	for _ in 0 .. nc {
		lays << &FaLayout{}
	}
	fa_fold_range(fp, &g, lays, 0, g.n, answers, done)
	for a in answers {
		if a.bail {
			lo.bail = true
			return lo
		}
	}
	lo.g = g
	lo.answers = answers
	return lo
}

// fa_wave_groups answers the groups of a packed key fa_wave_ok accepts on t workers, or none when
// the code span is wider than the rows, an int cell is past ±fa_drun_abs, or the rows pass 2^31:
// today's routes answer then.
fn fa_wave_groups(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int) ?(FaGroups, []&FaAnswer) {
	nch := l.chunks.len
	if nch == 0 {
		return none
	}
	total := l.starts[nch]
	if i64(total) >= i64(1) << 31 {
		return none
	}
	w := if t > nch { nch } else { t }
	span := 1 << u32(fp.pbits)
	// the owners' arrays no longer than the rows (a wide span over few rows: today's routes)
	if i64(span) > i64(total) {
		return none
	}
	nc := fp.cols.len
	mut icols := []int{}
	mut fcols := []int{}
	for ci in 0 .. nc {
		if fp.flt[ci] {
			fcols << ci
		} else {
			icols << ci
		}
	}
	ni := icols.len
	nf := fcols.len
	// the owner ranges: a power of two, at least four a worker, each 1 << sh codes
	mut pb := 0
	for (1 << u32(pb)) < w * 4 && pb < fp.pbits {
		pb++
	}
	np := 1 << u32(pb)
	sh := u32(fp.pbits - pb)
	mut own := &FaWaveOwn{
		gid:    []u32{len: span}
		ng:     []int{len: np}
		first:  []int{len: span}
		cnt:    []int{len: span}
		isum:   []i64{len: span * nc}
		need_m: []bool{len: nf}
		need_s: []bool{len: nf}
		ms:     [][]f64{len: nf}
		fb:     []FBlockSums{len: nf}
	}
	for o in fp.outs {
		if o.op in [.sum, .mean] && fp.flt[o.col] {
			k := fcols.index(o.col)
			if o.op == .mean {
				own.need_m[k] = true
			} else {
				own.need_s[k] = true
			}
		}
	}
	// slice 5: the correlations, their columns' means by code and their co-moments by group slot;
	// pass 1 in the workers' own arrays when every correlated column is int and the codes are few
	for oi, o in fp.outs {
		if o.op != .corr {
			continue
		}
		own.corr << oi
		for ci in [o.col, o.col2] {
			if ci !in own.mcols {
				own.mcols << ci
				own.mflt << fp.flt[ci]
				mk := if fp.flt[ci] { fcols.index(ci) } else { icols.index(ci) }
				own.mk << mk
			}
		}
		own.cm1 << own.mcols.index(o.col)
		own.cm2 << own.mcols.index(o.col2)
		own.cov << []f64{len: span}
		own.vx << []f64{len: span}
		own.vy << []f64{len: span}
	}
	nk := own.corr.len
	nm := own.mcols.len
	own1 := nk > 0 && span <= fa_wave_own1_max && !own.mflt.any(it)
	for m in 0 .. nm {
		own.mx << []f64{len: span}
		if own.mflt[m] && !own1 {
			// pass 1 of the waves folds a float column's mean: its left fold in row order
			own.need_m[own.mk[m]] = true
		}
	}
	// the passes of the waves: two when pass 1 is a run of them
	npass := if nk > 0 && !own1 { 2 } else { 1 }
	mut w1 := [][]i64{len: if own1 { w * (1 + nm) } else { 0 }}
	for k in 0 .. nf {
		if own.need_m[k] {
			own.ms[k] = []f64{len: span}
		}
		if own.need_s[k] {
			own.fb[k] = new_fblock_sums(span)
		}
	}
	crm := cx.chunk_rows_max
	// piece P23 (slice G): the ring and each worker's scratch die with the pass — the statement's
	// arena's on its threads (sg_un, fused_stmt_tmp.v)
	mut ring := &FaWaveRing{
		code: sg_un[u32](w * crm)
		off:  sg_un[u16](w * crm)
		ib:   [][]u8{len: ni}
		iw:   []int{len: w * ni}
		flt:  [][]f64{len: nf}
		soff: []int{len: w * (np + 1)}
		row0: []int{len: w}
	}
	for k in 0 .. ni {
		ring.ib[k] = sg_un[u8](w * crm * 8)
	}
	for k in 0 .. nf {
		ring.flt[k] = sg_un[f64](w * crm)
	}
	nwaves := (nch + w - 1) / w
	// the claims: step P of wave v at 2v, its step F at 2v + 1, step G at 2 * nwaves; the edges'
	// arrivals, then a bail's flag; slice 5's pass 1 chunks at 2 * nwaves + 3, its means' ranges at
	// 2 * nwaves + 4, a second pass of the waves from 2 * nwaves + 5
	mut ctl := []u32{len: 4 * nwaves + 5}
	pcl := unsafe { &u32(ctl.data) }
	mut locs := []&FaLocal{len: np, init: unsafe { nil }}
	// the steps' walls per worker (ns: P, F, edges, G, slice 5's pass 1 in the workers' arrays), read
	// only under CX_FA_WAVE_STATS=1
	mut tms := []i64{len: w * 5}
	ptm := unsafe { &i64(tms.data) }
	t00 := if fa_wave_stats { time.sys_mono_now() } else { u64(0) }
	fw_run_part(w, fn [l, p, fp, icols, fcols, ni, nf, nc, nch, w, np, sh, nwaves, pcl, ring, own, mut locs, ptm, nk, nm, own1, npass, span, mut w1] (i int) {
		pbar := unsafe { pcl + 2 * nwaves + 1 }
		pbad := unsafe { pcl + 2 * nwaves + 2 }
		rm := cx.chunk_rows_max
		// the worker's scratch, made once before its first claim
		mut codes := sg_un[i64](rm)
		mut at := sg_un[int](rm)
		mut gx := sg_un[int](rm)
		mut rcnt := []int{len: np}
		mut xs := [][]f64{len: nm}
		for m in 0 .. nm {
			xs[m] = sg_un[f64](rm)
		}
		mut edges := u32(0)
		mut tk := if fa_wave_stats { time.sys_mono_now() } else { u64(0) }
		if own1 {
			// slice 5's pass 1: chunks claimed into the worker's own by-code count and int sums, then
			// each owner range's means over the workers' arrays
			b := i * (1 + nm)
			for x in 0 .. 1 + nm {
				w1[b + x] = []i64{len: span}
			}
			for {
				q := int(C.atomic_fetch_add_u32(unsafe { pcl + 2 * nwaves + 3 }, 1))
				if q >= nch {
					break
				}
				if C.atomic_load_u32(pbad) != 0 {
					continue
				}
				if !fa_wave_own1_chunk(l, p, fp, own.mcols, q, w1, b, mut codes) {
					C.atomic_store_u32(pbad, 1)
				}
			}
			edges++
			fa_wave_bar(pbar, edges * u32(w))
			if C.atomic_load_u32(pbad) == 0 {
				for {
					r := int(C.atomic_fetch_add_u32(unsafe { pcl + 2 * nwaves + 4 }, 1))
					if r >= np {
						break
					}
					fa_wave_own1_mean(own, w1, w, r << sh, (r + 1) << sh)
				}
			}
			edges++
			fa_wave_bar(pbar, edges * u32(w))
			if fa_wave_stats {
				tk = fwv_tick(ptm, i * 5 + 4, tk)
			}
		}
		for ps in 0 .. npass {
			cb := if ps == 0 { 0 } else { 2 * nwaves + 5 }
			for v in 0 .. nwaves {
				lo := v * w
				hi := if lo + w < nch { lo + w } else { nch }
				for {
					q := int(C.atomic_fetch_add_u32(unsafe { pcl + cb + 2 * v }, 1))
					if lo + q >= hi {
						break
					}
					if C.atomic_load_u32(pbad) != 0 {
						continue
					}
					if !fa_wave_p(l, p, fp, icols, fcols, lo + q, q, np, sh, ring, mut codes, mut
						at, mut rcnt) {
						C.atomic_store_u32(pbad, 1)
					}
				}
				if fa_wave_stats {
					tk = fwv_tick(ptm, i * 5 + 0, tk)
				}
				edges++
				fa_wave_bar(pbar, edges * u32(w))
				if fa_wave_stats {
					tk = fwv_tick(ptm, i * 5 + 2, tk)
				}
				if C.atomic_load_u32(pbad) == 0 {
					for {
						r := int(C.atomic_fetch_add_u32(unsafe { pcl + cb + 2 * v + 1 }, 1))
						if r >= np {
							break
						}
						if ps == 0 {
							fa_wave_f(ring, own, icols, nf, nc, r, r << sh, hi - lo, np, mut gx)
						}
						// slice 5's pass 2: the co-moments, the range's groups opened (by fa_wave_f
						// just before, or by pass 1 of the waves)
						if nk > 0 && (own1 || ps == 1) {
							fa_wave_c(ring, own, ni, r, hi - lo, np, mut xs)
						}
					}
				}
				if fa_wave_stats {
					tk = fwv_tick(ptm, i * 5 + 1, tk)
				}
				edges++
				fa_wave_bar(pbar, edges * u32(w))
				if fa_wave_stats {
					tk = fwv_tick(ptm, i * 5 + 2, tk)
				}
			}
			if ps == 0 && npass == 2 {
				// slice 5: pass 1 of the waves done — each range's means by code
				if C.atomic_load_u32(pbad) == 0 {
					for {
						r := int(C.atomic_fetch_add_u32(unsafe { pcl + 2 * nwaves + 4 }, 1))
						if r >= np {
							break
						}
						fa_wave_means(own, nc, r << sh, (r + 1) << sh)
					}
				}
				edges++
				fa_wave_bar(pbar, edges * u32(w))
				if fa_wave_stats {
					tk = fwv_tick(ptm, i * 5 + 2, tk)
				}
			}
		}
		if C.atomic_load_u32(pbad) != 0 {
			return
		}
		for {
			r := int(C.atomic_fetch_add_u32(unsafe { pcl + 2 * nwaves }, 1))
			if r >= np {
				break
			}
			locs[r] = fa_wave_fold(fp, own, icols, fcols, r, r << sh)
		}
		if fa_wave_stats {
			fwv_tick(ptm, i * 5 + 3, tk)
		}
	})
	if ctl[2 * nwaves + 2] != 0 {
		g_fa_wave_bails++
		return none
	}
	g_fa_wave_runs++
	if nk > 0 {
		g_fa_wave_corr++
		if own1 {
			g_fa_wave_own1++
		}
	}
	if !fa_wave_stats {
		return fa_part_merge(fp, locs, total, t)
	}
	t1 := time.sys_mono_now()
	mg, ma := fa_part_merge(fp, locs, total, t)?
	t2 := time.sys_mono_now()
	mut mx := []i64{len: 5}
	for i in 0 .. w {
		for x in 0 .. 5 {
			if tms[i * 5 + x] > mx[x] {
				mx[x] = tms[i * 5 + x]
			}
		}
	}
	ms := [f64(mx[0]) / 1e6, f64(mx[1]) / 1e6, f64(mx[2]) / 1e6, f64(mx[3]) / 1e6,
		f64(t1 - t00) / 1e6, f64(t2 - t1) / 1e6, f64(mx[4]) / 1e6]
	eprintln('fa-wave: runs ${g_fa_wave_runs} wcode ${g_fa_wave_wcode} gsort ${g_fa_wave_gsort} few ${g_fa_wave_few} rows ${total} chunks ${nch} workers ${w} waves ${nwaves} span ${span} ranges ${np} ints ${ni} floats ${nf} groups ${mg.n} corr ${nk} own1 ${own1} passes ${npass} | p1 ${ms[6]:.2f} P ${ms[0]:.2f} F ${ms[1]:.2f} edges ${ms[2]:.2f} G ${ms[3]:.2f} pass ${ms[4]:.2f} merge ${ms[5]:.2f} ms')
	return mg, ma
}

// fwv_tick adds the time since `t0` to worker slot `x` of the steps' walls and answers now.
fn fwv_tick(ptm &i64, x int, t0 u64) u64 {
	t := time.sys_mono_now()
	unsafe {
		ptm[x] += i64(t - t0)
	}
	return t
}
