@[has_globals]
module code

import os
import cx
import sync.stdatomic

// fused_sel_agg.v — cx-core-code#273 slice 2 (design-core273a's design, piece P2: a [where]
// leaves a selection; nothing copies the kept rows). fl_agg_filtered answered a grouping whose
// [where]s precede its group-by in three steps: every kept row listed on the workers and joined
// on the caller's thread (fs_kept_rows_cmp, a fan-out of its own), the fields the key and the
// bindings read gathered from those rows into a list of their own (fj_gather_on), and the
// aggregate kernels run over that list (two to three more fan-outs). In cell box-p-dc273p's
// profiles the keep and the copy were 10 % of q15's wall and 27 % of q13's.
//
// A grouping of plain fields whose key packs into one code (fa_pack_plan_k) now reads the list
// itself through the selection, on the grouping's own workers. Codes few enough for an array (the
// code fold of fused_agg_drun.v, fa_drun_ok): each worker of the fold's walk keeps its chunks'
// rows with the selection's own kernels (fs_keep_chunk) and counts, first-rows and int-sums only
// those, keeping their row numbers for its listing pass, which writes only their codes and float
// cells (fa_drun_groups_sel). Many groups past the fold's span (q13's customers): the packed
// key's run route, whose count pass keeps each chunk's rows (fa_prun_count_kept) and whose
// listing pass writes only those into the partitions' runs (fa_irun_list_kept). No row list is
// joined and no column is gathered; the statement fans out as the same grouping without its
// [where]s does. The groups are the kept rows' codes in first-row order and every fold reads the
// same values in the same order as over the gathered list — the walker's bytes. A key neither
// route takes (a text key, few groups past the fold's span, one worker on the run route), or a
// computed binding, is gathered as before.
//
// g_fa_sel_agg counts the groupings answered so, g_fl_agg_gathers the filtered groupings that
// gathered (fused_sel_agg_test.v). fa_sel_agg_env_off (CX_FUSED_SEL_AGG=0) and g_fa_sel_agg_off
// (a test's): the kept rows listed and gathered, as before.
__global g_fa_sel_agg = u64(0)
__global g_fa_sel_agg_off = false
__global g_fl_agg_gathers = u64(0)
// g_fs_kept_lists counts the kept-row lists fs_kept_rows_cmp joined (fused_sel_agg_test.v: none
// for a grouping read through the selection)
__global g_fs_kept_lists = u64(0)

const fa_sel_agg_env_off = os.getenv('CX_FUSED_SEL_AGG') == '0'

// cx-core-code#273 piece P4 (design-core273b's design, TPC-H q11): a selection that keeps at most
// a quarter of the list takes the run route whatever its first chunk's groups, each partition's
// table and groups sized from its kept rows (fa_intern_runs_sel, fa_irun_fold). g_fa_sel_sized
// counts those passes; fa_sel_sized_env_off (CX_FUSED_SEL_SIZED=0) and g_fa_sel_sized_off (a
// test's): a first chunk of few groups gathers, and the tables grow, as before.
const fa_sel_sized_env_off = os.getenv('CX_FUSED_SEL_SIZED') == '0'

__global g_fa_sel_sized = u64(0)
__global g_fa_sel_sized_off = false

// P4 r2 (DESIGN-309 section 4 (b), cx-core-code#273): the route through the selection is taken
// only by the shape piece P4 names — a small filtered group-by whose scan grows no array (TPC-H
// q11's stock by part: the run route, a first chunk of few groups, a selection keeping at most a
// quarter of the list, each partition sized from its kept rows). Every other shape — the code
// fold (q15's lines by supplier: 4.86 ms through the selection, 3.22 gathered, box-p-pc273p4r)
// and many groups on the run route (q13's orders by customer, x1.226) — keeps today's route,
// gathered. g_fa_sel_ungated (a test's): the route as P2 r3 built it (fused_sel_agg_test.v).
__global g_fa_sel_ungated = false

// cx-core-code#309 piece P22 (sel-agg-scratch, design-core309l's slice F; TPC-H q11): the route's
// temporaries come from the statement's arena (fused_stmt_tmp.v) when the thread may carve there;
// g_fa_sel_scr_arrays counts them. fa_sel_scr_env_off (CX_SEL_AGG_SCRATCH=0) and g_fa_sel_scr_off
// (a test's): the heap, as before (fused_sel_agg_scratch_test.v). CX_STMT_SCRATCH_TMP=0 /
// CX_STMT_SCRATCH=0 turn it off too.
__global g_fa_sel_scr_arrays = u64(0)
__global g_fa_sel_scr_off = false

const fa_sel_scr_env_off = os.getenv('CX_SEL_AGG_SCRATCH') == '0'

// g_fa_sel_packed counts the rows whose key code a pass through the selection packed
// (fused_sel_agg_test.v)
__global g_fa_sel_packed = u64(0)

// fa_sel_scr_on answers whether the route's temporaries may come from the statement's arena.
@[inline]
fn fa_sel_scr_on() bool {
	return !fa_sel_scr_env_off && !g_fa_sel_scr_off && st_on()
}

// fa_sel_tmp_un is fa_unfilled for a temporary of the route's (P22): an array every slot of which
// its pass writes before it reads one, dropped before the pass returns and holding no reference —
// the statement's arena's when fa_sel_scr_on (as st_tmp_un), else the heap's, as before.
fn fa_sel_tmp_un[T](n int) []T {
	if n > 0 && fa_sel_scr_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			stdatomic.add_u64(&g_fa_sel_scr_arrays, 1)
			return st_view[T](p, n)
		}
	}
	return fa_unfilled[T](n)
}

// fa_sel_tmp is st_tmp for the route's temporaries (n zeroed slots), counted in g_fa_sel_scr_arrays.
fn fa_sel_tmp[T](n int) []T {
	if n > 0 && fa_sel_scr_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			stdatomic.add_u64(&g_fa_sel_scr_arrays, 1)
			return st_view[T](p, n)
		}
	}
	return []T{len: n}
}

// fa_sel_cap answers an empty array with room for m slots for the route's temporaries: the
// statement's arena's when fa_sel_scr_on (an append past m takes the heap, as an array's growth
// does), else the heap's.
fn fa_sel_cap[T](m int) []T {
	if m > 0 && fa_sel_scr_on() {
		p := st_carve(usize(m) * usize(sizeof(T)))
		if !isnil(p) {
			stdatomic.add_u64(&g_fa_sel_scr_arrays, 1)
			mut a := st_view[T](p, m)
			unsafe {
				a.len = 0
			}
			return a
		}
	}
	return []T{cap: m}
}

// FaSel is the selection a grouping reads its list through: the [where]s' plan and the
// comparisons of two kernel operands (fs_keep_chunk's).
struct FaSel {
	sf   &SfPlan
	cmps []FlCmp
	// the computed float bindings, by binding (calc[j]: binding j is one, read through the kept
	// rows' vectors, its expression exprs[j]); most: the kept rows past which the grouped pass
	// answers (fl_agg_filtered's half of the list for computed bindings)
	calc  []bool
	exprs []FlExpr
	most  int
}

// g_fa_sel_refused_passes counts the passes handed to the workers (g_fw_pass_runs) while
// fa_sel_agg judged a grouping it then refused: the passes a shape that keeps today's route paid
// for nothing (DESIGN-309 re-plan 7, piece P18: fa_pack_plan_k's range pass, 1 a refused shape;
// fused_sel_agg_test.v)
__global g_fa_sel_refused_passes = u64(0)

// fa_sel_agg answers fl_agg_filtered's comprehension `f` over `l` (plan `p`) through its
// selection, or none (fa_sel_agg_try); a refusal's passes are counted in g_fa_sel_refused_passes.
fn fa_sel_agg(f cx.ProgramForComp, p0 &FlPlan, l &cx.ShapedRecordList, env &MatchEnv, calc []int) ?cx.Node {
	np := g_fw_pass_runs
	if mv := fa_sel_agg_try(f, p0, l, env, calc) {
		return mv
	}
	g_fa_sel_refused_passes += g_fw_pass_runs - np
	return none
}

// fa_sel_shape_ok answers whether a grouping of `l` by plan `p0` is the shape P4 r2 lets through
// the selection (TPC-H q11's stock by part), from the plan's static shape and the columns' sealed
// bounds alone — no pass over the rows (DESIGN-309 re-plan 7 section 4, piece P18; the passes
// fa_sel_agg ran before it refused were 1 a refused shape: fa_pack_plan_k's range pass). It holds
// when each of these does:
//   - the run route can run: several workers, several chunks, its switches on (as fa_sel_agg
//     tests after the pack, below);
//   - the key is int fields whose first chunk's bounds (cx.Column.int_bounds: they hold 0 and
//     every value) leave at most fa_part_min_groups codes — a first chunk of few groups for
//     certain, as fa_part_estimate would count them (q11: 3,076 parts in partsupp's first chunk);
//     many groups (q13's orders by customer, q15's lines by supplier) are today's route;
//   - every [where] is the probe of a map's int keys ([$present [$map:get M $x.F]], not
//     negated), and one keeps at most a quarter of the list: its keys that read present at most
//     a quarter of the values field F can hold (its chunks' bounds' span, at most the rows) —
//     q11's 400 suppliers of 10,000. A field comparison is not q11's shape: today's route.
// fa_intern_runs_sel still counts the kept rows and declines past a quarter.
fn fa_sel_shape_ok(l &cx.ShapedRecordList, p0 &FlPlan) bool {
	nch := l.chunks.len
	if fused_workers(nch) <= 1 || nch <= 1 {
		return false
	}
	if fk_on && (fa_pack_runs_env_off || g_fa_pack_runs_off) {
		return false
	}
	if p0.key.len == 1 && (fa_int_runs_env_off || g_fa_int_runs_off) {
		return false
	}
	if fa_sel_sized_env_off || g_fa_sel_sized_off {
		return false
	}
	// the key: int fields, the first chunk's codes few
	rows0 := i64(l.chunks[0].rows)
	mut groups := i64(1)
	for e in p0.key {
		if e.field < 0 || l.chunks[0].col(e.field).kind() != .integer {
			return false
		}
		_, span := fa_int_chunks_span(l, e.field, 0, 1, fa_pack_span)
		if span == 0 {
			return false
		}
		groups *= i64(span)
		if groups > i64(fa_part_min_groups) {
			return false
		}
	}
	if groups > rows0 {
		groups = rows0
	}
	if groups > i64(fa_part_min_groups) {
		return false
	}
	// the selection: int probes only, one keeping at most a quarter
	if p0.cmps.len != 0 || p0.sf.preds.len == 0 || p0.joins.len != 0 {
		return false
	}
	n := i64(l.len())
	mut quarter := false
	for pd in p0.sf.preds {
		if isnil(pd.probe) || pd.probe.text || pd.probe.neg || !isnil(pd.tree) || pd.ors.len != 0
			|| !isnil(pd.lkc) || pd.boolf || pd.f < 0 {
			return false
		}
		if l.chunks[0].col(pd.f).kind() != .integer {
			return false
		}
		_, span := fa_int_chunks_span(l, pd.f, 0, nch, fa_pack_span)
		if span == 0 {
			continue
		}
		mut present := i64(0)
		for u in pd.probe.used {
			if u == 1 {
				present++
			}
		}
		vals := if i64(span) < n { i64(span) } else { n }
		if present * 4 <= vals {
			quarter = true
		}
	}
	return quarter
}

// fa_sel_agg_try answers fl_agg_filtered's comprehension `f` over `l` (plan `p`) through its
// selection, or none: the switch is off, a binding is no plain field, or the key is not one the
// code fold takes (fl_agg_filtered gathers then).
fn fa_sel_agg_try(f cx.ProgramForComp, p0 &FlPlan, l &cx.ShapedRecordList, env &MatchEnv, calc []int) ?cx.Node {
	if fa_sel_agg_env_off || g_fa_sel_agg_off {
		return none
	}
	nch := l.chunks.len
	if nch == 0 || l.len() < fused_min_rows {
		return none
	}
	for e in p0.key {
		if !e.is_field() {
			return none
		}
	}
	// a computed binding (fl_agg_filtered's calc: every [where] precedes it) is planned as a float
	// column of the list (a stand-in no reader reads) and read from the kept rows' vectors
	mut iscalc := []bool{len: p0.exprs.len}
	for j in calc {
		iscalc[j] = true
	}
	for j, e in p0.exprs {
		if !e.is_field() && !iscalc[j] {
			return none
		}
	}
	// P18 (DESIGN-309 re-plan 7 section 4): gated, the shape is judged before fa_plan,
	// fa_pack_plan_k's range pass and fa_part_estimate — a refused shape pays no pass over its rows
	if !g_fa_sel_ungated && !fa_sel_shape_ok(l, p0) {
		return none
	}
	mut exprs2 := p0.exprs.clone()
	if calc.len > 0 {
		sf := fa_sel_float_field(l)?
		for j in calc {
			exprs2[j] = FlExpr{
				field: sf
			}
		}
	}
	p := &FlPlan{
		...*p0
		exprs: exprs2
	}
	mut fp := fa_plan(f, p, l, env)?
	if fp.parts.len < 1 || fp.ktext.any(it) || fp.having.len != 0 {
		return none
	}
	if calc.len > 0 {
		// a computed column's values are read by its folds alone: sums, means, the least and
		// most (no row of the list is read for it)
		for o in fp.outs {
			if o.op !in [.key, .count, .sum, .mean, .min, .max, .alias, .kcast] {
				return none
			}
			if o.op in [.sum, .mean, .min, .max] && iscalc[fp.cols[o.col]] && !fp.flt[o.col] {
				return none
			}
		}
	}
	t := fused_workers(nch)
	// the key's code over every row of the list: a span the kept rows' codes lie in
	fa_pack_plan_k(l, mut fp, t, 1)
	if !fp.pack {
		return none
	}
	sel := &FaSel{
		sf:    &p0.sf
		cmps:  p0.cmps
		calc:  iscalc
		exprs: p0.exprs
		most:  if calc.len > 0 { l.len() / 2 } else { max_int }
	}
	// codes few enough for an array: the code fold (fused_agg_drun.v) — P4 r2: not q11's shape,
	// not tried (q15's lines by supplier read 4.86 ms so, 3.22 gathered); a key the fold would
	// take goes on to the run route's test below, which q11's shape passes and q15's does not
	if fa_drun_ok(&fp) && g_fa_sel_ungated {
		if g, answers := fa_drun_groups_sel(l, p, &fp, t, sel) {
			g_fa_sel_agg++
			return fa_agg_finish(f, l, env, fp, g, answers, t)
		}
	}
	// many groups: the packed key's run route, its count pass keeping each chunk's rows and its
	// listing pass reading only those (TPC-H q13's orders by customer: a span past the code fold's)
	pack_runs := !fk_on || !(fa_pack_runs_env_off || g_fa_pack_runs_off)
	int_runs := fp.parts.len > 1 || !(fa_int_runs_env_off || g_fa_int_runs_off)
	if t <= 1 || nch <= 1 || !pack_runs || !int_runs {
		return none
	}
	// cx-core-code#273 piece P4 (TPC-H q11's stock by part): a first chunk of few groups takes the
	// run route too when the selection keeps at most a quarter of the list — a key past the code
	// fold's span, its groups up to one a kept row (q11: 4 % of partsupp kept, about a part a kept
	// row), which the gather grouped on the caller's thread over one chunk, its table grown from
	// 1,024 slots
	many := fa_part_estimate(l, &fp, fa_part_min_groups)
	if !many && (fa_sel_sized_env_off || g_fa_sel_sized_off) {
		return none
	}
	// P4 r2: many groups on the run route is not q11's shape — today's route (q13's orders by
	// customer read x1.226 so); a first chunk of few groups goes on, and takes the route only
	// when the selection keeps at most a quarter of the list (fa_intern_runs_sel's `few`)
	if many && !g_fa_sel_ungated {
		return none
	}
	fan := fa_part_fan(l, &fp, t)
	fp.sel = sel
	if !fa_intern_runs_sel(l, p, mut fp, t, fan, !many) {
		fa_runs_release(mut fp)
		return none
	}
	g, answers := fa_part_groups(l, p, &fp, t) or {
		fa_runs_release(mut fp)
		return none
	}
	fa_runs_release(mut fp)
	g_fa_sel_agg++
	return fa_agg_finish(f, l, env, fp, g, answers, t)
}

// FaSelKept is a selection's kept rows by chunk: each chunk's rows in row order (rows[chi]) and
// their number (n[chi]), written by the run route's count pass (fa_prun_count_kept) and read by
// its listing pass (fa_irun_list_kept).
@[heap]
struct FaSelKept {
mut:
	rows [][]u16
	n    []int
	bad  []bool // a chunk whose computed binding no kernel reads (fa_irun_list_kept)
}

// fa_intern_runs_sel is fa_intern_runs for a packed key over the rows selection fp.sel keeps:
// the count pass keeps each chunk's rows and counts them by partition, the listing pass writes
// only them. false: a column the selection's kernels do not read (nothing is laid out).
fn fa_intern_runs_sel(l &cx.ShapedRecordList, p &FlPlan, mut fp FaPlan, t int, fan int, few bool) bool {
	nch := l.chunks.len
	w := if t > nch { nch } else { t }
	np := w * fan
	mut ks := &FaSelKept{
		rows: [][]u16{len: nch}
		n:    []int{len: nch}
		bad:  []bool{len: nch}
	}
	mut cnts := [][]int{len: w}
	mut oks := []bool{len: w}
	fpc := unsafe { &fp }
	fw_run_part(w, fn [l, fpc, nch, w, np, mut ks, mut cnts, mut oks] (i int) {
		c, ok := fa_prun_count_kept(l, fpc, mut ks, nch * i / w, nch * (i + 1) / w, np)
		cnts[i] = c
		oks[i] = ok
	})
	if oks.any(!it) {
		return false
	}
	// kept rows too few for a fused pass, or past the selection's bound: the passes before
	mut kept := 0
	for c in cnts {
		for x in c {
			kept += x
		}
	}
	if kept < fused_min_rows || kept > fp.sel.most {
		return false
	}
	// cx-core-code#273 piece P4: a selection keeping at most a quarter of the list sizes each
	// partition's table and groups from its kept rows (fa_irun_fold: a group a row at most, no
	// growth); a first chunk of few groups takes the run route only so
	selective := kept <= l.len() / 4 && !(fa_sel_sized_env_off || g_fa_sel_sized_off)
	if few && !selective {
		return false
	}
	fp.sel_sized = selective
	if selective {
		g_fa_sel_sized++
	}
	fp.sel_kept = ks
	fa_irun_place(l, p, mut fp, cnts, w, np, fan, []&cx.Column{}, []&cx.Column{})
	fp.sel_kept = unsafe { nil }
	return !ks.bad.any(it)
}

// fa_prun_count_kept is fa_prun_count over the rows of chunks [c_lo, c_hi) selection fp.sel
// keeps, writing each chunk's kept rows into `ks`; false: a column the selection's kernels do
// not read.
fn fa_prun_count_kept(l &cx.ShapedRecordList, fp &FaPlan, mut ks FaSelKept, c_lo int, c_hi int, np int) ([]int, bool) {
	mut cnt := []int{len: np}
	pc := unsafe { &int(cnt.data) }
	unp := u32(np)
	mut codes := fa_sel_tmp_un[i64](cx.chunk_rows_max)
	pcd := unsafe { &i64(codes.data) }
	ps0 := fa_sel_tmp_un[int](cx.chunk_rows_max)
	ps := unsafe { &int(ps0.data) }
	sel := fp.sel
	lead := fcr_lead(sel.cmps)
	mut rks := []&FcrRank{cap: lead}
	for _ in 0 .. lead {
		rks << &FcrRank{}
	}
	mut sftabs := sf_tabs_of()
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		if ch.rows == 0 {
			continue
		}
		n := fs_keep_chunk(ch, sel.sf, sel.cmps, ps, rks, mut sftabs)
		if n < 0 {
			return cnt, false
		}
		ks.n[chi] = n
		if n == 0 {
			continue
		}
		mut kr := []u16{len: n}
		pkr := unsafe { &u16(kr.data) }
		fa_pack_codes_sel(ch, fp, l.starts[chi], ps, unsafe { nil }, n, mut codes)
		for t in 0 .. n {
			unsafe {
				i := ps[t]
				pkr[t] = u16(i)
				pc[fa_code_hash(pcd[i]) % unp]++
			}
		}
		ks.rows[chi] = kr
	}
	return cnt, true
}

// fa_irun_list_kept is fa_irun_list's packed-key step for chunk `chi` (first row row0) over the
// rows fp.sel_kept holds for it: each kept row's code, hash and entry written at its partition's
// cursor (pc, np partitions), its slot in `pat`, then each read column's cells at those slots.
fn fa_irun_list_kept(ch &cx.Chunk, p &FlPlan, fp &FaPlan, chi int, row0 int, np int, pc &int, pat &int, mut codes []i64) {
	ks := fp.sel_kept
	n := ks.n[chi]
	if n == 0 {
		return
	}
	kr := unsafe { &u16(ks.rows[chi].data) }
	fa_pack_codes_sel(ch, fp, row0, unsafe { nil }, kr, n, mut codes)
	pcode := unsafe { &i64(codes.data) }
	ent := unsafe { &u32(fp.irun_ent.data) }
	hsh := unsafe { &u32(fp.irun_hash.data) }
	pcd := unsafe { &i64(fp.irun_code.data) }
	unp := u32(np)
	e0 := u32(chi) << 16
	for t in 0 .. n {
		unsafe {
			i := int(kr[t])
			pk := pcode[i]
			h := fa_code_hash(pk)
			pp := h % unp
			j := pc[pp]
			pc[pp] = j + 1
			pat[t] = j
			ent[j] = e0 | u32(i)
			hsh[j] = h
			pcd[j] = pk
		}
	}
	sel := fp.sel
	mut kpi := []int{}
	for ci in 0 .. fp.cols.len {
		if sel.calc[fp.cols[ci]] {
			// a computed float binding: its values at the kept rows (fa_sel_calc_vals)
			if kpi.len == 0 {
				kpi = fa_sel_rows_int(kr, n)
			}
			cv := fa_sel_calc_vals(ch, sel.exprs[fp.cols[ci]], unsafe { &int(kpi.data) }, n) or {
				mut ksm := unsafe { ks }
				ksm.bad[chi] = true
				return
			}
			pf := unsafe { &f64(fp.irun_f[ci].data) }
			pv := unsafe { &f64(cv.flts.data) }
			for t in 0 .. n {
				unsafe {
					pf[pat[t]] = if cv.kc { pv[t] } else { pv[kr[t]] }
				}
			}
			continue
		}
		rc := ch.col(p.exprs[fp.cols[ci]].field)
		if fp.flt[ci] {
			pf := unsafe { &f64(fp.irun_f[ci].data) }
			for t in 0 .. n {
				unsafe {
					pf[pat[t]] = rc.float_value(int(kr[t]))
				}
			}
		} else {
			pi := unsafe { &i64(fp.irun_i[ci].data) }
			for t in 0 .. n {
				unsafe {
					pi[pat[t]] = rc.int_value(int(kr[t]))
				}
			}
		}
		if fp.nul[ci] {
			pok := unsafe { &bool(fp.irun_ok[ci].data) }
			for t in 0 .. n {
				unsafe {
					pok[pat[t]] = rc.valid_at(int(kr[t]))
				}
			}
		}
	}
}

// fa_drun_walk_sel is fa_drun_walk over the rows of chunks [c_lo, c_hi) that selection `sel`
// keeps: each kept row's code counted, its first row kept, its int columns summed (and their
// greatest and least cells taken, fi) by code; the
// kept rows' numbers in their chunks (kr, chunk after chunk; kn, each chunk's count) are kept for
// fa_drun_list_sel. bad: an int cell past the bound or a column the selection's kernels do not
// read.
fn fa_drun_walk_sel(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, icols []int, fi &FaDrunI, c_lo int, c_hi int, np int, sh u32, sel &FaSel) FaDrunW {
	span := 1 << u32(fp.pbits)
	ni := icols.len
	mut r := FaDrunW{
		cnt:  []u32{len: span}
		fst:  []u32{len: span}
		isum: []i64{len: span * ni}
		pcnt: []int{len: np}
		kn:   []int{len: c_hi - c_lo}
	}
	if fi.anx {
		r.imax = []i64{len: span * ni, init: min_i64}
	}
	if fi.ann {
		r.imin = []i64{len: span * ni, init: max_i64}
	}
	pmx := unsafe { &i64(r.imax.data) }
	pmn := unsafe { &i64(r.imin.data) }
	mut total := 0
	for ci in c_lo .. c_hi {
		total += l.chunks[ci].rows
	}
	r.kr = fa_unfilled[u16](total)
	pkr := unsafe { &u16(r.kr.data) }
	mut nk := 0
	mut codes := fa_unfilled[i64](cx.chunk_rows_max)
	pcode := unsafe { &i64(codes.data) }
	ps0 := fa_unfilled[int](cx.chunk_rows_max)
	ps := unsafe { &int(ps0.data) }
	lead := fcr_lead(sel.cmps)
	mut rks := []&FcrRank{cap: lead}
	for _ in 0 .. lead {
		rks << &FcrRank{}
	}
	mut sftabs := sf_tabs_of()
	pcn := unsafe { &u32(r.cnt.data) }
	pfs := unsafe { &u32(r.fst.data) }
	pis := unsafe { &i64(r.isum.data) }
	ppc := unsafe { &int(r.pcnt.data) }
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		if ch.rows == 0 {
			continue
		}
		n := fs_keep_chunk(ch, sel.sf, sel.cmps, ps, rks, mut sftabs)
		if n < 0 {
			r.bad = true
			r.sel_bail = true
			return r
		}
		r.kn[chi - c_lo] = n
		if n == 0 {
			continue
		}
		row0 := l.starts[chi]
		fa_pack_codes_sel(ch, fp, row0, ps, unsafe { nil }, n, mut codes)
		for t in 0 .. n {
			unsafe {
				i := ps[t]
				pkr[nk + t] = u16(i)
				c := pcode[i]
				if pcn[c] == 0 {
					pfs[c] = u32(row0 + i + 1)
				}
				pcn[c]++
				ppc[c >> sh]++
			}
		}
		nk += n
		for k in 0 .. ni {
			rc := ch.col(p.exprs[fp.cols[icols[k]]].field)
			if fi.sum[k] {
				for t in 0 .. n {
					i := unsafe { ps[t] }
					v := rc.int_value(i)
					if v > fa_drun_abs || v < -fa_drun_abs {
						r.bad = true
						return r
					}
					unsafe {
						pis[pcode[i] * ni + k] += v
					}
				}
			}
			// a maximum and a minimum are the same in any order: exact, with no bound (fa_drun_walk)
			if fi.max[k] {
				for t in 0 .. n {
					i := unsafe { ps[t] }
					v := rc.int_value(i)
					unsafe {
						y := pcode[i] * ni + k
						if v > pmx[y] {
							pmx[y] = v
						}
					}
				}
			}
			if fi.min[k] {
				for t in 0 .. n {
					i := unsafe { ps[t] }
					v := rc.int_value(i)
					unsafe {
						y := pcode[i] * ni + k
						if v < pmn[y] {
							pmn[y] = v
						}
					}
				}
			}
		}
	}
	return r
}

// fa_drun_list_sel is fa_drun_list over the kept rows walk `kw` recorded for chunks
// [c_lo, c_hi): each kept row's code and float cells written into its code range's run from
// `start`, in row order.
fn fa_drun_list_sel(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, fcols []int, c_lo int, c_hi int, sh u32, start []int, rcode []u32, rf [][]f64, kw FaDrunW, sel &FaSel) bool {
	mut cur := start.clone()
	pc := unsafe { &int(cur.data) }
	prc := unsafe { &u32(rcode.data) }
	mut at := fa_unfilled[int](cx.chunk_rows_max)
	pat := unsafe { &int(at.data) }
	mut codes := fa_unfilled[i64](cx.chunk_rows_max)
	pcode := unsafe { &i64(codes.data) }
	pkr := unsafe { &u16(kw.kr.data) }
	mut nk := 0
	for chi in c_lo .. c_hi {
		n := kw.kn[chi - c_lo]
		if n == 0 {
			continue
		}
		ch := l.chunks[chi]
		fa_pack_codes_sel(ch, fp, l.starts[chi], unsafe { nil }, unsafe { pkr + nk }, n, mut codes)
		for t in 0 .. n {
			unsafe {
				c := pcode[int(pkr[nk + t])]
				pp := int(c >> sh)
				j := pc[pp]
				pc[pp] = j + 1
				pat[t] = j
				prc[j] = u32(c)
			}
		}
		mut kpi := []int{}
		for k, ci in fcols {
			pf := unsafe { &f64(rf[k].data) }
			if sel.calc[fp.cols[ci]] {
				// a computed float binding: its values at the kept rows (fa_sel_calc_vals)
				if kpi.len == 0 {
					kpi = fa_sel_rows_int(unsafe { pkr + nk }, n)
				}
				cv := fa_sel_calc_vals(ch, sel.exprs[fp.cols[ci]], unsafe { &int(kpi.data) }, n) or {
					return false
				}
				pv := unsafe { &f64(cv.flts.data) }
				for t in 0 .. n {
					unsafe {
						pf[pat[t]] = if cv.kc { pv[t] } else { pv[pkr[nk + t]] }
					}
				}
				continue
			}
			rc := ch.col(p.exprs[fp.cols[ci]].field)
			for t in 0 .. n {
				unsafe {
					pf[pat[t]] = rc.float_value(int(pkr[nk + t]))
				}
			}
		}
		nk += n
	}
	return true
}

// FaCalcVals is a computed float binding's values over a chunk: the kept rows' alone, t-th for
// the t-th kept row (kc), or every row's.
struct FaCalcVals {
	flts []f64
	kc   bool
}

// fa_sel_calc_vals answers computed float binding `e` over chunk `ch` for its kept rows kp[0 ..
// n): the kept rows' fold (fl_arith_kept: the same IEEE operations on the same operands, a kept
// row's value the walker's bit for bit), or, past its quarter of the chunk, every row's
// (fl_vec); none when neither reads it as floats with no missing value.
fn fa_sel_calc_vals(ch &cx.Chunk, e FlExpr, kp &int, n int) ?FaCalcVals {
	if v := fl_arith_kept(ch, e, kp, n, unsafe { nil }, true) {
		if v.vk == .float_ {
			return FaCalcVals{
				flts: v.flts
				kc:   v.kc
			}
		}
	}
	v := fl_vec(ch, e)?
	if v.vk != .float_ || v.flts.len < ch.rows || v.miss.any(it) {
		return none
	}
	return FaCalcVals{
		flts: v.flts
	}
}

// fa_pack_codes_sel is fa_pack_codes for the n rows of chunk `ch` a selection keeps (their
// numbers in the chunk, ascending: ki, or k16 when ki is nil): when they are fewer than half the
// chunk's rows only their codes are written, each at its row's place in `codes` (the other places
// are not read); else every row's, as fa_pack_codes writes them. q15 keeps 8 % of lineitem: every
// row's code packed in the walk and again in the listing pass cost more than the gather saved.
fn fa_pack_codes_sel(ch &cx.Chunk, fp &FaPlan, row0 int, ki &int, k16 &u16, n int, mut codes []i64) {
	if n * 2 >= ch.rows {
		fa_pack_codes(ch, fp, row0, mut codes)
		stdatomic.add_u64(&g_fa_sel_packed, ch.rows)
		return
	}
	stdatomic.add_u64(&g_fa_sel_packed, n)
	// the kept rows' numbers as ints (k16's widened once)
	mut kw := []int{}
	mut kp := unsafe { ki }
	if isnil(ki) {
		kw = []int{len: n}
		for t in 0 .. n {
			kw[t] = int(unsafe { k16[t] })
		}
		kp = unsafe { &int(kw.data) }
	}
	pc := unsafe { &i64(codes.data) }
	for x, f in fp.parts {
		sh := u64(fp.pshift[x])
		if fp.ktext[x] {
			tc := unsafe { &u32(fp.tcodes[x].data) }
			for t in 0 .. n {
				unsafe {
					i := kp[t]
					v := i64(tc[row0 + i]) << sh
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
			continue
		}
		c := ch.col(f)
		if fp.kdict[x] {
			for t in 0 .. n {
				unsafe {
					i := kp[t]
					v := i64(c.dict_index(i)) << sh
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
		} else {
			base := fp.pbase[x]
			for t in 0 .. n {
				unsafe {
					i := kp[t]
					v := (c.int_value(i) - base) << sh
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
		}
	}
}

// fa_sel_rows_int answers kept rows kr[0 .. n) as ints (the kernels' row lists).
fn fa_sel_rows_int(kr &u16, n int) []int {
	mut r := []int{len: n}
	for t in 0 .. n {
		r[t] = int(unsafe { kr[t] })
	}
	return r
}

// fa_sel_float_field answers a float column of `l` whose first chunk has no null or absent cell
// (a computed binding's stand-in for fa_plan, which checks every chunk), or none.
fn fa_sel_float_field(l &cx.ShapedRecordList) ?int {
	if l.chunks.len == 0 {
		return none
	}
	ch := l.chunks[0]
	for i in 0 .. ch.col_count() {
		c := ch.col(i)
		if c.kind() == .float64 && c.scalar_type() == .float_type && c.null_count() == 0
			&& c.absent_count() == 0 {
			return i
		}
	}
	return none
}
