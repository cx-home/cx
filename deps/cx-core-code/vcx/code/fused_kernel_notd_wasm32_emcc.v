@[has_globals]
module code

import cx
import sync
import strings
import hash.fnv1a
import os
import sync.stdatomic

// fused_kernel — the native column kernels of a fused pass (cx-core-code#169,
// columnar.md §5.7: `cx build` compiles the plan to calls into the same
// kernels, and within a pass it fuses the expression kernels into one loop
// per chunk). The first kernel is a group-by pass's int folds (fa_scan): one
// C loop per chunk that counts each row's group and folds every int column
// the plan only sums or averages, all in one pass over the rows, where the
// walker's engine makes one pass for the counts and one per column. Its
// source is generated for the plan's shape (the read columns' count, which
// of them are folded, which a mean reads, each column's integer width in the
// chunk), so a different shape is a different kernel.
//
// Where it runs: the training run of `cx build --native` (CX_NATIVE_EMIT)
// generates it through native_load, so its source lands in the emit
// directory beside the defs' and OUT links it under its key; OUT
// (native_aot) finds it in its table. A shape OUT's training run never saw
// has no kernel in the table, and OUT takes the V loop for that chunk, never
// the C compiler. Every other run takes the V loop.
//
// The kernel's answer is the V loop's exactly: the same counts, the same
// checked left fold per (group, column) in row order with its prefix
// extremes, and a bail (1) on the same overflow or a mean's prefix past
// ±2^53, after which the pass leaves the comprehension to the walker as the
// V loop does.

__global (
	g_fk_mu    = sync.new_mutex()
	g_fk_cache map[string]voidptr
)

const fk_on = native_aot || native_train

// https://github.com/cx-home/cx-core-code/issues/339 S5b (a): the training run of `cx build
// --native` generates the fa-isum units for every chunk shape of a grouping it answers, whatever
// route its own workers take — a build trained at all cores answers a many-group int key by the
// packed / partitioned route, which calls no fa-isum, and OUT run at one worker (fa_scan) then
// found 'kernel fa-isum … not linked' and walked the V loop (H2O g5). g_fk_isum_trained counts
// the units so generated; CX_FA_ISUM_TRAIN=0 / g_fk_isum_train_off: only the route's own
__global g_fk_isum_trained = u64(0)
__global g_fk_isum_train_off = false

const fa_isum_train_env_name = 'CX_FA_ISUM_TRAIN'
const fa_isum_train_env_off = os.getenv(fa_isum_train_env_name) == '0'

// FkIsum is the kernel's C signature: rows, each row's group, the groups'
// counts, the folded columns' value pointers, then the sums, prefix maxima,
// prefix minima and folded-cell counts per (group, read column).
type FkIsum = fn (int, &int, &int, &voidptr, &i64, &i64, &i64, &int) int

// fk_isum_src is the C source of the int-fold kernel for read columns `cols`
// (their indices among the plan's nc read columns), `means` (a mean reads
// it) and `widths` (bytes per value in this chunk)
//
// one (https://github.com/cx-home/cx-core-code/issues/339 S5b): the scan is the pass's one part —
// the checked add only, no prefix extremes, a mean's value and prefix held inside ±2^53 in the
// loop (a different source, so a different unit; with one false the source is the one of before)
fn fk_isum_src(nc int, cols []int, means []bool, widths []int, one bool) string {
	mut b := strings.new_builder(1024)
	b.write_string('/* cx fused kernel fa-isum (cx-core-code#169): nc=${nc} cols=${cols} means=${means} widths=${widths}${if one {
		' one=true'
	} else {
		''
	}} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int rows, const int* pg, int* pcnt, void* const* vp, int64_t* psum, int64_t* pmx, int64_t* pmn, int* pnn) {\n')
	for j, w in widths {
		ty := match w {
			1 { 'int8_t' }
			2 { 'int16_t' }
			4 { 'int32_t' }
			else { 'int64_t' }
		}
		b.write_string('  const ${ty}* c${j} = (const ${ty}*)vp[${j}];\n')
	}
	b.write_string('  for (int i = 0; i < rows; i++) {\n    int g = pg[i];\n    pcnt[g]++;\n')
	if one {
		for j, ci in cols {
			b.write_string('    {\n      int64_t v = (int64_t)c${j}[i];\n      int x = g * ${nc} + ${ci};\n      int64_t s;\n')
			b.write_string('      if (__builtin_add_overflow(psum[x], v, &s)) return 1;\n')
			if means[j] {
				b.write_string('      if (v > ${fa_exact_max}LL || v < -${fa_exact_max}LL || s > ${fa_exact_max}LL || s < -${fa_exact_max}LL) return 1;\n')
			}
			b.write_string('      psum[x] = s;\n      pnn[x]++;\n    }\n')
		}
		b.write_string('  }\n  return 0;\n}\n')
		return b.str()
	}
	for j, ci in cols {
		b.write_string('    {\n      int64_t v = (int64_t)c${j}[i];\n')
		if means[j] {
			b.write_string('      if (v > ${fa_exact_max}LL || v < -${fa_exact_max}LL) return 1;\n')
		}
		b.write_string('      int x = g * ${nc} + ${ci};\n      pnn[x]++;\n      int64_t s;\n')
		b.write_string('      if (__builtin_add_overflow(psum[x], v, &s)) return 1;\n')
		b.write_string('      psum[x] = s;\n      if (s > pmx[x]) pmx[x] = s;\n      if (s < pmn[x]) pmn[x] = s;\n    }\n')
	}
	b.write_string('  }\n  return 0;\n}\n')
	return b.str()
}

// fk_find answers the kernel compiled from `src`: OUT's linked one (never
// the C compiler there), the training run's generated one, else none
fn fk_find(src string, name string) ?voidptr {
	g_fk_mu.lock()
	if f := g_fk_cache[src] {
		g_fk_mu.unlock()
		return if f == unsafe { nil } { none } else { f }
	}
	mut f := unsafe { nil }
	if native_aot {
		k := fnv1a.sum64_string(src + native_cflags)
		if p := native_aot_find(k) {
			f = p
		}
		if native_trace {
			native_tr('cx-native: kernel ${name} ${k:016x} ${if f == unsafe { nil } { 'not linked' } else { 'linked' }}')
		}
	} else if native_train {
		f = native_load(src) or { unsafe { nil } }
		if native_trace {
			native_tr('cx-native: kernel ${name} generated ${f != unsafe { nil }}')
		}
	}
	g_fk_cache[src] = f
	g_fk_mu.unlock()
	return if f == unsafe { nil } { none } else { f }
}

// fk_isum_chunk runs the kernel over one chunk's rows when the plan's folded
// columns are plain integer columns there (no null cell); it answers
// (ran, bail) — not ran: the caller's V loop does the chunk.
fn fk_isum_chunk(ch &cx.Chunk, p &FlPlan, fp &FaPlan, rows int, pg &int, pcnt &int, psum &i64, pmx &i64, pmn &i64, pnn &int, one bool) (bool, bool) {
	if !fk_on || rows == 0 {
		return false, false
	}
	cols, means, widths, vps := fk_isum_shape(ch, p, fp) or { return false, false }
	src := fk_isum_src(fp.cols.len, cols, means, widths, one)
	f := fk_find(src, 'fa-isum') or { return false, false }
	k := unsafe { FkIsum(f) }
	rc := k(rows, pg, pcnt, unsafe { &voidptr(vps.data) }, psum, pmx, pmn, pnn)
	return true, rc != 0
}

// fk_isum_shape answers a chunk's folded columns for the fa-isum kernel (their read-column
// indices, mean flags, widths and value pointers), or none when one is not a plain integer
// column there (a null cell, another kind or width) or the plan folds no int column
fn fk_isum_shape(ch &cx.Chunk, p &FlPlan, fp &FaPlan) ?([]int, []bool, []int, []voidptr) {
	mut cols := []int{cap: fp.cols.len}
	mut means := []bool{cap: fp.cols.len}
	mut widths := []int{cap: fp.cols.len}
	mut vps := []voidptr{cap: fp.cols.len}
	for ci in 0 .. fp.cols.len {
		if !fp.isum[ci] {
			continue
		}
		if fp.nul[ci] {
			return none
		}
		c := ch.col(p.exprs[fp.cols[ci]].field)
		if c.kind() != .integer || !c.all_valid() || c.width() !in [1, 2, 4, 8] {
			return none
		}
		cols << ci
		means << fp.imean[ci]
		widths << c.width()
		vps << c.values_ptr()
	}
	if cols.len == 0 {
		return none
	}
	return cols, means, widths, vps
}

// fk_isum_train (the training run only): generates the fa-isum units of every chunk shape of
// list `l` under plan `fp` — the one-part unit (S5b) and the range unit — so OUT links them
// whatever route this run's workers take (a many-group key's packed route calls none);
// g_fk_isum_trained counts the units it generated
fn fk_isum_train(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan) {
	if !native_train || fa_isum_train_env_off || g_fk_isum_train_off || !fp.isum.any(it) {
		return
	}
	mut seen := map[string]bool{}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		cols, means, widths, _ := fk_isum_shape(ch, p, fp) or { continue }
		for one in [false, true] {
			src := fk_isum_src(fp.cols.len, cols, means, widths, one)
			if src in seen {
				continue
			}
			seen[src] = true
			g_fk_mu.lock()
			had := src in g_fk_cache
			g_fk_mu.unlock()
			if had {
				continue
			}
			if _ := fk_find(src, 'fa-isum') {
				stdatomic.add_u64(&g_fk_isum_trained, 1)
			}
		}
	}
}

// The second kernel (cx-core-code#169): the partitioned pass's fold over a one-part text key's
// intern partitions (fused_agg_part.v, fa_part_fold with elo >= 0). A partition's entries are in
// row order, so they come as runs within one chunk; one C loop walks a run: each row's group is
// its string's local code (code / np, first-appearance order in the partition, so a new group is
// always the next one), a new group's slots start at zero with its first row, and the counts and
// every int column the plan only sums or averages fold there — the V loop's checked left fold per
// (group, column) in row order, with its bail on an overflow, a mean's value or prefix past
// ±2^53, or a code past the next group.

// FkPart is the kernel's C signature: the run's most entries, the entries, the chunk, the text
// codes (per row), np, the chunk's first row, the groups so far (in and out), each entry's group,
// the groups' first rows and counts, the folded columns' value pointers, then the sums and folded
// cells per (group, read column); it answers the entries it walked, or -1 (bail).
type FkPart = fn (int, &u32, u32, &u32, u32, int, &int, &int, &int, &int, &voidptr, &i64, &int) int

// fk_part_src is the C source of the partitioned kernel for nc read columns, the folded ones
// `cols` (`means`: a mean reads it; `widths`: bytes per value in this chunk)
fn fk_part_src(nc int, cols []int, means []bool, widths []int) string {
	mut b := strings.new_builder(1024)
	b.write_string('/* cx fused kernel fa-part (cx-core-code#169): nc=${nc} cols=${cols} means=${means} widths=${widths} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int m, const uint32_t* ent, uint32_t chi, const uint32_t* codes, uint32_t unp, int row0, int* png, int* lg, int* first, int* cnt, void* const* vp, int64_t* psum, int* pnn) {\n')
	for j, w in widths {
		ty := match w {
			1 { 'int8_t' }
			2 { 'int16_t' }
			4 { 'int32_t' }
			else { 'int64_t' }
		}
		b.write_string('  const ${ty}* c${j} = (const ${ty}*)vp[${j}];\n')
	}
	b.write_string('  int ng = *png;\n  int q = 0;\n  for (; q < m; q++) {\n    uint32_t e = ent[q];\n    if ((e >> 16) != chi) break;\n')
	b.write_string('    int i = (int)(e & 0xffff);\n    int r = row0 + i;\n    int g = (int)(codes[r] / unp);\n')
	b.write_string('    if (g > ng) { *png = ng; return -1; }\n')
	b.write_string('    if (g == ng) {\n      first[g] = r;\n      cnt[g] = 0;\n      for (int z = 0; z < ${nc}; z++) { psum[g * ${nc} + z] = 0; pnn[g * ${nc} + z] = 0; }\n      ng++;\n    }\n')
	b.write_string('    cnt[g]++;\n    lg[q] = g;\n')
	for j, ci in cols {
		b.write_string('    {\n      int64_t v = (int64_t)c${j}[i];\n      int x = g * ${nc} + ${ci};\n      int64_t s;\n')
		b.write_string('      if (__builtin_add_overflow(psum[x], v, &s)) { *png = ng; return -1; }\n      psum[x] = s;\n')
		if means[j] {
			b.write_string('      if (v > ${fa_exact_max}LL || v < -${fa_exact_max}LL || s > ${fa_exact_max}LL || s < -${fa_exact_max}LL) { *png = ng; return -1; }\n')
		}
		b.write_string('      pnn[x]++;\n    }\n')
	}
	b.write_string('  }\n  *png = ng;\n  return q;\n}\n')
	return b.str()
}

// fk_part_run runs the partitioned kernel over the run of partition entries from elo + q that lie
// in one chunk, when the plan's folded columns are plain integer columns there (no null cell);
// it answers the entries walked (0: not run, the V loop takes the entry) or -1 (bail), and the
// groups found so far. The
// groups' slots are grown to hold a new group per entry of the run before the call, and their
// lengths set to the groups found after it.
fn fk_part_run(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, elo int, q int, nr int, tc &u32, unp u32, ng int, plg &int, mut g FaGroups, mut mm FkMemo) (int, int) {
	if !fk_on || q >= nr {
		return 0, ng
	}
	e := unsafe { (&u32(fp.ipart_ent.data))[elo + q] }
	chi := int(e >> 16)
	ch := l.chunks[chi]
	nc := fp.cols.len
	if mm.vp.len == 0 {
		mm.vp = []voidptr{len: nc + 1, init: unsafe { nil }}
		mm.key = []int{len: nc}
	}
	// the folded columns' value pointers and widths in this chunk; the kernel of the previous
	// chunk's shape is reused when the widths are the same (no source built or looked up per run)
	mut j := 0
	mut same := mm.ok
	for ci in 0 .. nc {
		if !fp.isum[ci] {
			continue
		}
		if fp.nul[ci] {
			return 0, ng
		}
		c := ch.col(p.exprs[fp.cols[ci]].field)
		if c.kind() != .integer || !c.all_valid() || c.width() !in [1, 2, 4, 8] {
			return 0, ng
		}
		if mm.key[j] != c.width() {
			mm.key[j] = c.width()
			same = false
		}
		mm.vp[j] = c.values_ptr()
		j++
	}
	if !same {
		mut cols := []int{cap: nc}
		mut means := []bool{cap: nc}
		for ci in 0 .. nc {
			if fp.isum[ci] {
				cols << ci
				means << fp.imean[ci]
			}
		}
		src := fk_part_src(nc, cols, means, mm.key[..j])
		mm.f = fk_find(src, 'fa-part') or { unsafe { nil } }
		mm.ok = true
	}
	if mm.f == unsafe { nil } {
		return 0, ng
	}
	k := unsafe { FkPart(mm.f) }
	m := if nr - q < ch.rows { nr - q } else { ch.rows }
	n0 := ng
	g.first.ensure_cap(n0 + m)
	g.counts.ensure_cap(n0 + m)
	g.isum.ensure_cap((n0 + m) * nc)
	g.inn.ensure_cap((n0 + m) * nc)
	mut n1 := n0
	rc := k(m, unsafe { &u32(fp.ipart_ent.data) + elo + q }, u32(chi), tc, unp, l.starts[chi],
		&n1, unsafe { plg + q }, unsafe { &int(g.first.data) }, unsafe { &int(g.counts.data) },
		unsafe { &voidptr(mm.vp.data) }, unsafe { &i64(g.isum.data) }, unsafe { &int(g.inn.data) })
	if rc < 0 {
		return -1, ng
	}
	d := n1 - n0
	unsafe {
		g.first.grow_len(d)
		g.counts.grow_len(d)
		g.isum.grow_len(d * nc)
		g.inn.grow_len(d * nc)
	}
	return rc, n1
}

// The third kernel (cx-core-code#169): the partitioned pass's layout (fused_agg_part.v,
// fa_part_lay_rows). Each column the plan does not only sum (a float mean, an int max or min, a
// median, a correlation) is laid out per group in row order; one C loop walks a partition's run
// of entries in one chunk and writes every such column's value of each entry into its group's
// next slot (one slot per group: every column's value of an entry goes to the same place).

// FkLay is the kernel's C signature: the run's most entries, the entries, the chunk, each entry's
// group, the groups' next slots, the laid-out columns' value pointers, then their outputs; it
// answers the entries it walked.
type FkLay = fn (int, &u32, u32, &int, &int, &voidptr, &voidptr) int

// fk_lay_src is the C source of the layout kernel for the laid-out columns, float (`flts`) or int
// of `widths` bytes per value in this chunk
fn fk_lay_src(flts []bool, widths []int) string {
	mut b := strings.new_builder(1024)
	b.write_string('/* cx fused kernel fa-lay (cx-core-code#169): flts=${flts} widths=${widths} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int m, const uint32_t* ent, uint32_t chi, const int* lg, int* slot, void* const* vp, void* const* op) {\n')
	for j, w in widths {
		if flts[j] {
			b.write_string('  const double* c${j} = (const double*)vp[${j}];\n  double* o${j} = (double*)op[${j}];\n')
			continue
		}
		ty := match w {
			1 { 'int8_t' }
			2 { 'int16_t' }
			4 { 'int32_t' }
			else { 'int64_t' }
		}
		b.write_string('  const ${ty}* c${j} = (const ${ty}*)vp[${j}];\n  int64_t* o${j} = (int64_t*)op[${j}];\n')
	}
	b.write_string('  int q = 0;\n  for (; q < m; q++) {\n    uint32_t e = ent[q];\n    if ((e >> 16) != chi) break;\n')
	b.write_string('    int i = (int)(e & 0xffff);\n    int x = slot[lg[q]]++;\n')
	for j, _ in widths {
		if flts[j] {
			b.write_string('    o${j}[x] = c${j}[i];\n')
		} else {
			b.write_string('    o${j}[x] = (int64_t)c${j}[i];\n')
		}
	}
	b.write_string('  }\n  return q;\n}\n')
	return b.str()
}

// fk_lay_run runs the layout kernel over the run of partition entries from elo + q that lie in one
// chunk, when the laid-out columns `lcs` are plain float64 or integer columns there (no null cell);
// it answers the entries walked (0: not run, the V loop takes the run).
fn fk_lay_run(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, elo int, q int, nr int, lcs []int, outs []voidptr, plg &int, psl &int, mut mm FkMemo) int {
	if !fk_on || q >= nr || lcs.len == 0 {
		return 0
	}
	e := unsafe { (&u32(fp.ipart_ent.data))[elo + q] }
	chi := int(e >> 16)
	ch := l.chunks[chi]
	if mm.vp.len == 0 {
		mm.vp = []voidptr{len: lcs.len + 1, init: unsafe { nil }}
		mm.key = []int{len: lcs.len}
	}
	// the laid-out columns' value pointers and widths (a float column's 8) in this chunk; the
	// previous chunk's kernel is reused when the widths are the same
	mut same := mm.ok
	for j, ci in lcs {
		c := ch.col(p.exprs[fp.cols[ci]].field)
		if !c.all_valid() {
			return 0
		}
		mut w := 8
		if fp.flt[ci] {
			if c.kind() != .float64 {
				return 0
			}
		} else {
			if c.kind() != .integer || c.width() !in [1, 2, 4, 8] {
				return 0
			}
			w = c.width()
		}
		if mm.key[j] != w {
			mm.key[j] = w
			same = false
		}
		mm.vp[j] = c.values_ptr()
	}
	if !same {
		mut flts := []bool{cap: lcs.len}
		for ci in lcs {
			flts << fp.flt[ci]
		}
		src := fk_lay_src(flts, mm.key)
		mm.f = fk_find(src, 'fa-lay') or { unsafe { nil } }
		mm.ok = true
	}
	if mm.f == unsafe { nil } {
		return 0
	}
	k := unsafe { FkLay(mm.f) }
	m := if nr - q < ch.rows { nr - q } else { ch.rows }
	return k(m, unsafe { &u32(fp.ipart_ent.data) + elo + q }, u32(chi), unsafe { plg + q }, psl,
		unsafe { &voidptr(mm.vp.data) }, unsafe { &voidptr(outs.data) })
}

// The grouped pass's kernel (cx-core-code#169 on #163's grouped pass, fused_list.v fl_scan: TPC-H
// q1 as written — [where]s before the [group-by], product bindings, a tuple key). The V loop
// finds each kept row's group; then one C loop over the kept rows folds every summed-only column
// whose values are decimals (signed i64 mantissas at one scale) into a partial per (touched group,
// column) for the chunk: the first touch zeroes the group's partials and lists the group, every
// step is a checked i64 add, and an overflow answers 1 (bail) with nothing kept — the chunk then
// takes the V loop, which appends every kept row's value. Each touched group's partial is then one
// value of its column: the walker's [$sum] over decimals folds on the exact lane, so it is their
// exact sum in any grouping and a partial in place of its run is the same answer (fl_merge_cols
// folds partials and runs alike). An int column is not folded here: its [$sum] is a checked i64
// left fold whose error depends on each row-order prefix. The source depends only on the count of
// folded columns.

// FkGsum is the kernel's C signature: the kept rows' count, their rows in the chunk (nil: rows
// 0..n), each kept row's group, the folded columns' values (i64 per chunk row, or a decimal128
// column's cells read in place: `raw`), the partials per
// (group, folded column), the groups' touched flags, the touched list and its length (out).
type FkGsum = fn (int, &int, &int, &voidptr, &i64, &u8, &int, &int) int

fn fk_gsum_src(raw []bool) string {
	ns := raw.len
	name := if raw.any(it) { 'fl-gsum-col' } else { 'fl-gsum' }
	mut b := strings.new_builder(1024)
	b.write_string('/* cx fused kernel ${name} (cx-core-code#169): ns=${ns} raw=${raw} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int nk, const int* kp, const int* pg, void* const* vp, int64_t* acc, uint8_t* hit, int* tl, int* pnt) {\n')
	for j in 0 .. ns {
		if raw[j] {
			b.write_string('  const uint64_t* c${j} = (const uint64_t*)vp[${j}];\n')
		} else {
			b.write_string('  const int64_t* c${j} = (const int64_t*)vp[${j}];\n')
		}
	}
	b.write_string('  int nt = 0;\n  for (int t = 0; t < nk; t++) {\n    int i = kp ? kp[t] : t;\n    int g = pg[t];\n')
	b.write_string('    int64_t* a = acc + (int64_t)g * ${ns};\n')
	b.write_string('    if (!hit[g]) {\n      hit[g] = 1;\n      tl[nt++] = g;\n')
	for j in 0 .. ns {
		b.write_string('      a[${j}] = 0;\n')
	}
	b.write_string('    }\n')
	for j in 0 .. ns {
		if raw[j] {
			// a decimal128 cell as fl_vec reads it: its two's-complement 128 bits as an i64
			// mantissa; a cell past ±(2^63 − 1) bails
			b.write_string('    {\n      uint64_t lo = c${j}[2 * i], hi = c${j}[2 * i + 1];\n')
			b.write_string('      if (!((hi == 0 && (lo >> 63) == 0) || (hi == ~0ULL && (lo >> 63) == 1 && lo != (1ULL << 63)))) { *pnt = nt; return 1; }\n')
			b.write_string('      if (__builtin_add_overflow(a[${j}], (int64_t)lo, &a[${j}])) { *pnt = nt; return 1; }\n    }\n')
		} else {
			b.write_string('    if (__builtin_add_overflow(a[${j}], c${j}[i], &a[${j}])) { *pnt = nt; return 1; }\n')
		}
	}
	b.write_string('  }\n  *pnt = nt;\n  return 0;\n}\n')
	return b.str()
}

// fk_gsum_chunk runs the grouped pass's kernel over a chunk's nk kept rows (kp: their rows, nil
// for every row; pg: each kept row's group) for the folded columns' values `vps`: it answers
// (ran, touched groups) — not ran: no kernel here, or a bail (every touched flag is cleared again),
// and the caller's V loop appends the rows' values.
fn fk_gsum_chunk(nk int, kp &int, pg &int, vps []voidptr, raw []bool, acc &i64, hit &u8, tl &int) (bool, int) {
	if !fk_on || nk == 0 || vps.len == 0 {
		return false, 0
	}
	src := fk_gsum_src(raw)
	f := fk_find(src, if raw.any(it) { 'fl-gsum-col' } else { 'fl-gsum' }) or { return false, 0 }
	k := unsafe { FkGsum(f) }
	mut nt := 0
	rc := k(nk, kp, pg, unsafe { &voidptr(vps.data) }, acc, hit, tl, &nt)
	if rc != 0 {
		for x in 0 .. nt {
			unsafe {
				hit[tl[x]] = 0
			}
		}
		return false, 0
	}
	return true, nt
}

// The grouped pass's key kernel (cx-core-code#169, fused_list.v fl_scan): every key part a
// dictionary text column (TPC-H q1's return flag and line status). One C loop over the chunk's kept
// rows mixes each row's parts' dictionary codes into one index (code_k times its stride, the
// product of the earlier parts' dictionary sizes) into the chunk's group map; a mapped row's group
// is written and counted. A code the map has not seen returns its kept-row position to V, which
// finds or opens the group by the key's image (the walker's equality) and maps the code, then the
// loop resumes there. No step can fail, so there is no bail. The source depends on the parts' count
// and their index widths.

// FkGkey is the kernel's C signature: the first kept row, the kept rows' count, their rows (nil:
// rows 0..n), the parts' index pointers, the strides, the group map, each kept row's group (out)
// and the groups' counts; it answers the kept-row position of the first unmapped code, or n.
type FkGkey = fn (int, int, &int, &voidptr, &int, &int, &int, &int) int

fn fk_gkey_src(widths []int) string {
	mut b := strings.new_builder(1024)
	b.write_string('/* cx fused kernel fl-gkey (cx-core-code#169): widths=${widths} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int t, int nk, const int* kp, void* const* ki, const int* st, const int* pm, int* pg, int* cnt) {\n')
	for j, w in widths {
		ty := match w {
			1 { 'uint8_t' }
			2 { 'uint16_t' }
			else { 'uint32_t' }
		}
		b.write_string('  const ${ty}* k${j} = (const ${ty}*)ki[${j}];\n')
	}
	b.write_string('  for (; t < nk; t++) {\n    int i = kp ? kp[t] : t;\n    int code = 0')
	for j in 0 .. widths.len {
		b.write_string(' + (int)k${j}[i] * st[${j}]')
	}
	b.write_string(';\n    int g = pm[code];\n    if (g < 0) return t;\n    pg[t] = g;\n    cnt[g]++;\n  }\n  return nk;\n}\n')
	return b.str()
}

// fk_gkey_find answers the key kernel for index widths `widths`, or nil (no kernel here).
fn fk_gkey_find(widths []int) voidptr {
	if !fk_on {
		return unsafe { nil }
	}
	return fk_find(fk_gkey_src(widths), 'fl-gkey') or { unsafe { nil } }
}

// fk_gkey_run runs key kernel `f` from kept row t: the position of the first unmapped code, or nk.
@[inline]
fn fk_gkey_run(f voidptr, t int, nk int, kp &int, ki []voidptr, st []int, pm []int, pg &int, cnt &int) int {
	k := unsafe { FkGkey(f) }
	return k(t, nk, kp, unsafe { &voidptr(ki.data) }, unsafe { &int(st.data) }, unsafe { &int(pm.data) },
		pg, cnt)
}

// The grouped pass's arithmetic kernel (cx-core-code#169 on #163's :mul): a binding's + - * tree
// (fused_list.v FlExpr; TPC-H q1's [* $l.p [- 1 $l.d]]) folded per row in one C loop, where
// fl_arith_num made a column per step in V. Every step is fl_arith_num's: left to right over the
// kids, on the decimal fixed point when any kid is a decimal (+ and - at the wider scale, each
// operand shifted by 10^k checked; * at the summed scale), each op checked against the i64. A step
// past the i64 answers 1 and the chunk takes fl_arith_num, which answers as before; a scale past
// 18 or a literal of i64's least value is never compiled. The source carries the tree's shape, its
// literals and its scales; the leaves (field columns, read as fl_num_of reads them) come by pointer.

// FkArith is the kernel's C signature: rows, the leaves' values (i64 per row), the answer per row.
type FkArith = fn (int, &voidptr, &i64) int

struct FkArithGen {
mut:
	b      strings.Builder
	leaves []voidptr
	i64s   []bool // per leaf: an i64 column (fl_num_of's copy), else a chunk column read in place
	keep   [][]i64
	nv     int
}

// fk_arith_term emits the C of e's value for row i: its expression text, whether it is a decimal,
// its scale; none for a tree the kernel does not compile.
fn fk_arith_term(ch &cx.Chunk, e FlExpr, mut gen FkArithGen) ?(string, bool, i32) {
	if e.lit_flt {
		return none // a float literal: the fold's float path (fl_arith_flt)
	}
	if e.lit {
		if e.lit_m == min_i64 {
			return none
		}
		return '((int64_t)${e.lit_m}LL)', e.lit_dec, e.lit_s
	}
	if e.op == 0 {
		// a plain decimal128 or int field is read in place: a decimal128 cell as fl_vec reads it
		// (its two's-complement 128 bits as an i64 mantissa, a cell past ±(2^63 − 1) answers 1, as
		// fl_vec answers none), an int cell widened
		if e.is_field() {
			c := ch.col(e.field)
			if c.all_valid() {
				k := c.kind()
				st := c.scalar_type()
				j := gen.leaves.len
				if k == .decimal128 && st == .decimal_type {
					gen.leaves << c.values_ptr()
					gen.i64s << false
					v := gen.nv
					gen.nv += 1
					gen.b.write_string('    uint64_t lo${v} = ((const uint64_t*)vp[${j}])[2 * i], hi${v} = ((const uint64_t*)vp[${j}])[2 * i + 1];\n')
					gen.b.write_string('    if (!((hi${v} == 0 && (lo${v} >> 63) == 0) || (hi${v} == ~0ULL && (lo${v} >> 63) == 1 && lo${v} != (1ULL << 63)))) return 1;\n')
					return '((int64_t)lo${v})', true, c.decimal_scale()
				}
				if k == .integer && st == .int_type && c.width() in [1, 2, 4, 8] {
					ty := match c.width() {
						1 { 'int8_t' }
						2 { 'int16_t' }
						4 { 'int32_t' }
						else { 'int64_t' }
					}
					gen.leaves << c.values_ptr()
					gen.i64s << false
					return '((int64_t)((const ${ty}*)vp[${j}])[i])', false, i32(0)
				}
			}
		}
		n := fl_num_of(ch, e)?
		if n.is_c {
			return none
		}
		j := gen.leaves.len
		gen.keep << n.v
		gen.leaves << voidptr(n.v.data)
		gen.i64s << true
		return 'c${j}[i]', n.dec, n.scale
	}
	mut terms := []string{cap: e.kids.len}
	mut scales := []i32{cap: e.kids.len}
	mut dec := false
	for k in e.kids {
		t, d, s := fk_arith_term(ch, k, mut gen)?
		terms << t
		scales << s
		dec = dec || d
	}
	mut acc := terms[0]
	mut asc := scales[0]
	for t in 1 .. terms.len {
		mut sc := i32(0)
		mut sa := i32(0)
		mut sb := i32(0)
		if dec {
			if e.op == `*` {
				sc = asc + scales[t]
			} else {
				sc = if asc > scales[t] { asc } else { scales[t] }
				sa = sc - asc
				sb = sc - scales[t]
			}
			if sc > 18 || sa >= sf_pow10.len || sb >= sf_pow10.len {
				return none
			}
		}
		v := gen.nv
		gen.nv += 1
		gen.b.write_string('    int64_t x${v} = ${acc}, y${v} = ${terms[t]}, r${v};\n')
		if sa > 0 {
			gen.b.write_string('    if (__builtin_mul_overflow(x${v}, (int64_t)${sf_pow10[sa]}LL, &x${v})) return 1;\n')
		}
		if sb > 0 {
			gen.b.write_string('    if (__builtin_mul_overflow(y${v}, (int64_t)${sf_pow10[sb]}LL, &y${v})) return 1;\n')
		}
		f := match e.op {
			`+` { 'add' }
			`-` { 'sub' }
			else { 'mul' }
		}
		gen.b.write_string('    if (__builtin_${f}_overflow(x${v}, y${v}, &r${v})) return 1;\n')
		acc = 'r${v}'
		asc = if dec { sc } else { i32(0) }
	}
	return acc, dec, asc
}

// fk_arith_vec answers arithmetic tree `e` over chunk `ch` by the kernel, or none (no kernel here,
// a tree it does not compile, or a step past the i64): the caller's fl_arith_num answers then.
fn fk_arith_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	if !fk_on || e.op == 0 || ch.rows == 0 {
		return none
	}
	mut gen := FkArithGen{
		b: strings.new_builder(512)
	}
	r, dec, scale := fk_arith_term(ch, e, mut gen)?
	body := gen.b.str()
	mut b := strings.new_builder(1024)
	inplace := gen.i64s.any(!it)
	name := if inplace { 'fl-arith-col' } else { 'fl-arith' }
	b.write_string('/* cx fused kernel ${name} (cx-core-code#169): leaves=${gen.leaves.len} */\n')
	b.write_string('#include <stdint.h>\n')
	b.write_string('int cxn_main(int rows, void* const* vp, int64_t* out) {\n')
	for j in 0 .. gen.leaves.len {
		if gen.i64s[j] {
			b.write_string('  const int64_t* c${j} = (const int64_t*)vp[${j}];\n')
		}
	}
	b.write_string('  for (int i = 0; i < rows; i++) {\n')
	b.write_string(body)
	b.write_string('    out[i] = ${r};\n  }\n  return 0;\n}\n')
	src := b.str()
	f := fk_find(src, name) or { return none }
	k := unsafe { FkArith(f) }
	mut out := []i64{len: ch.rows}
	if k(ch.rows, unsafe { &voidptr(gen.leaves.data) }, unsafe { &i64(out.data) }) != 0 {
		return none
	}
	return FlVec{
		vk:    if dec { .dec } else { .int_ }
		ints:  out
		scale: scale
	}
}
