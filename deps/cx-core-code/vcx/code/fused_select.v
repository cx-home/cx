@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_select.v — a filtered pass-through of a shaped record list is a shaped record list
// (cx-core-code#163: TPC-H q14, q3, q10 …; cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [?for [in $r $x] [where [>= $r.ship "1995-09-01"]] [where [< $r.ship "1995-10-01"]] [yield $r]]
//
// answers what the walker answers — the records of $x every [where] keeps, in order — as a shaped
// record list over $x's fields: each [where] is the filtered sum's comparison of one field with a
// literal (sf_where_preds, fused_sum_filter.v), an equality or inequality of one, or an and / or /
// not of those over one field (sf_tree_of: a text field's read once per dictionary entry); each
// chunk's rows the [where]s keep are found on its columns (sf_keep_col, no frame and no record per
// row) and the
// kept rows' cells are gathered a chunk at a time (fj_gather_on). The answer stays a shaped record
// list, so a hash join (fused_join.v) or a grouping (fused_list.v) over it takes its kernel: a side
// filtered before a join was a list of maps, and the join over it walked every pair.
//
// Anything else — another clause, a [where] of another shape, a yield other than the record
// itself, a column with a null or absent cell, a field that does not gather — answers false before
// anything is evaluated, and the walker runs the comprehension.

// g_fused_select_runs counts the selections answered on the columns (a test reads it).
__global g_fused_select_runs = u64(0)

// g_fs_ord_typed_keys counts the [order-by] keys of a fused selection whose every value was an int
// (or every value a float) and was compared as one, no node_compare per comparison
// (cx-core-code#272 q11; fused_select_ord_test.v reads it).
__global g_fs_ord_typed_keys = u64(0)

// g_fs_ord_kept counts the selections whose [order-by] lookup keys were read over the kept rows
// only, gathered into one chunk (fs_order_rows; fused_select_bind_test.v)
__global g_fs_ord_kept = u64(0)

fn eval_for_comp_fused_select(f0 cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	mut f := f0
	if fused_off || g_fused_force_off || f.path.len > 0 || f.outer_form == .map
		|| f.yield_form == .map || f.yield_form == .array || f.clauses.len < 2
		|| !isnil(env.eval_budget) || (!isnil(env.state) && env.state.strict) {
		return cx.mk_null(), false
	}
	if _ := f.yield_value {
		return cx.mk_null(), false
	}
	c0 := f.clauses[0]
	l := fj_list_of(c0, mut env) or { return cx.mk_null(), false }
	if l.flags != 0 || l.len() < fused_floor() {
		return cx.mk_null(), false
	}
	keys := fj_keys(l) or { return cx.mk_null(), false }
	// cx-core-code#272 (q02): bindings of fields and lookups, read where they are named in the
	// [where]s, the [order-by] keys and the yield (sb_inline, fused_bind_sum.v). The record reports
	// the clauses as written (fs_report_inlined): the inlined comprehension's clauses are the written
	// ones but the bindings, in order
	fw := f
	inlined := f.clauses.any(it.kind == .binding)
	if inlined {
		f = sb_inline(f, c0.bind, keys, l, &env, true) or { return cx.mk_null(), false }
	}
	mut pr_w := PlanRun{}
	if inlined {
		pr_w = PlanRun{
			...pr
		}
		pr = plan_run_begin(&f, pr_w.source, cx.mk_null())
	}
	defer {
		if inlined {
			pr = fs_report_inlined(pr_w, pr, fw, c0.bind, keys)
		}
	}
	// the yield is the record itself, or (lever 13) a record of kernel values over it
	// (fused_select_rec.v)
	mut recs := []FsRecOut{}
	// cx-core-code#272: or one field of the record (q22's [yield $c.c_acctbal]), its cells read
	// from the field's column at the kept rows (fs_field_col)
	mut yf := -1
	if f.yield is cx.ProgramBinding {
		yb := f.yield as cx.ProgramBinding
		if yb.name != c0.bind || yb.type_test() != '' {
			return cx.mk_null(), false
		}
		if yb.path().len > 0 {
			if f.clauses.any(it.join) {
				return cx.mk_null(), false
			}
			yf = fs_field_col(f.yield, c0.bind, keys, l)
			if yf < 0 {
				return cx.mk_null(), false
			}
		}
	} else {
		recs = fs_rec_outs(f.yield, c0.bind, keys, l, &env) or { return cx.mk_null(), false }
	}
	for ops in [sf_select_ops, sf_tree_names] {
		for op in ops {
			if fused_name_rebound(op, &env) {
				return cx.mk_null(), false
			}
		}
	}
	// cx-core-code#272 (q18's [order-by $o.o_totalprice desc $o.o_orderdate] [limit 100]): an
	// [order-by] of the records' fields after the [where]s, and a [limit] of an int literal after
	// it, sort and cut the kept rows (fs_order_of / fs_order_rows)
	mut nf := f.clauses.len
	mut lim := -1
	if nf > 2 && f.clauses[nf - 1].kind == .limit {
		lim = fs_limit_of(f.clauses[nf - 1]) or { return cx.mk_null(), false }
		nf--
	}
	mut ord := FsOrder{}
	if nf > 2 && f.clauses[nf - 1].kind == .order_by {
		ord = fs_order_of(f.clauses[nf - 1], c0.bind, keys, l, &env) or { return cx.mk_null(), false }
		nf--
	}
	if (lim >= 0 && ord.fields.len == 0) || (ord.fields.len > 0 && f.clauses.any(it.join)) {
		return cx.mk_null(), false
	}
	mut preds := []SfPred{}
	mut rows := []int{}
	mut joined := false
	if f.clauses.any(it.join) {
		// cx-core-code#251: inner [join]s filtering the rows (fused_list_join.v)
		rows, preds = fs_join_rows(f, l, keys, &env) or { return cx.mk_null(), false }
		joined = true
	} else {
		preds = sf_where_preds_x(f.clauses[1..nf], c0.bind, keys, l, sf_select_ops, &env, true) or {
			return cx.mk_null(), false
		}
		p := SfPlan{
			preds: preds
			ya:    -1
			yb:    -1
		}
		rows = fs_kept_rows(l, &p) or { return cx.mk_null(), false }
		if ord.fields.len > 0 {
			rows = fs_order_rows(l, rows, ord, lim) or { return cx.mk_null(), false }
		}
	}
	if yf >= 0 {
		mut items := []cx.Node{cap: rows.len}
		mut ci := 0
		for r in rows {
			if r < l.starts[ci] {
				ci = 0 // ordered rows (fs_order_rows) need not rise
			}
			for ci + 1 < l.chunks.len && r >= l.starts[ci + 1] {
				ci++
			}
			items << l.chunks[ci].col(yf).cell(r - l.starts[ci])
		}
		fs_plan_report(mut pr, l, keys, preds)
		if ord.fields.len > 0 {
			pr.set(nf, 'kernel', 'sort')
			if lim >= 0 {
				pr.set(nf + 1, 'kernel', 'limit')
			}
		}
		g_fused_select_runs++
		g_fused_runs++
		return for_comp_shape(f, items)!, true
	}
	name := if f.outer_form == .array { arr_marker_name } else { '' }
	mut outs := []FjOut{cap: keys.len}
	for i, k in keys {
		outs << FjOut{
			name:  k
			side:  0
			field: i
		}
	}
	mut answer := if rows.len == 0 {
		cx.list_of_chunks([]&cx.Chunk{})
	} else {
		fj_gather_on(l, l, outs, fj_matches_of(rows, rows), true) or { return cx.mk_null(), false }
	}
	if recs.len > 0 {
		answer = fs_rec_list(answer, recs) or { return cx.mk_null(), false }
	}
	if joined {
		pr.fused = true
		pr.cores = fused_workers(l.chunks.len)
		pr.set(0, 'kernel', 'scan')
		pr.columns = keys
	} else {
		fs_plan_report(mut pr, l, keys, preds)
		if ord.fields.len > 0 {
			pr.set(nf, 'kernel', 'sort')
			if lim >= 0 {
				pr.set(nf + 1, 'kernel', 'limit')
			}
		}
	}
	g_fused_select_runs++
	g_fused_runs++
	if joined {
		g_fused_list_join_runs++
	}
	return cx.mk_shaped_record_list(name, answer), true
}

// fs_kept_rows answers the rows of `l` (list-wide, in order) every [where] of plan `p` keeps, the
// chunks split among the workers in row order; none when a column cannot be read so (a literal its
// scale cannot hold, a mantissa past the i64).
fn fs_kept_rows(l &cx.ShapedRecordList, p &SfPlan) ?[]int {
	return fs_kept_rows_cmp(l, p, []FlCmp{})
}

// fs_kept_rows_cmp is fs_kept_rows with comparisons of two kernel operands (FlCmp, lever 9's two
// fields) judged after the plan's [where]s on the rows they keep (cx-core-code#272, q21's
// [where [> $l.l_receiptdate $l.l_commitdate]]); none when a comparison cannot decide a row (a
// missing value, operands of two kinds: the walker's to decide).
fn fs_kept_rows_cmp(l &cx.ShapedRecordList, p &SfPlan, cmps []FlCmp) ?[]int {
	g_fs_kept_lists++
	nch := l.chunks.len
	nw := fused_workers(nch)
	if nw <= 1 {
		part := fs_kept_range(l, p, cmps, 0, nch)
		if part.bail {
			return none
		}
		return part.rows
	}
	// piece 78 (pool): the kept workers (fused_pool.v)
	mut parts := []FsKept{len: nw}
	kpp := unsafe { &FsKept(parts.data) }
	fw_run(nw, fn [l, p, cmps, nch, nw, kpp] (w int) {
		unsafe {
			kpp[w] = fs_kept_range_x(l, p, cmps, nch * w / nw, nch * (w + 1) / nw, true)
		}
	})
	// the workers' rows are copied into the answer below: their mappings (piece 142) end here
	defer {
		for part in parts {
			fs_kept_free(part)
		}
	}
	mut n := 0
	for part in parts {
		if part.bail {
			return none
		}
		n += part.rows.len
	}
	// piece P19 stmt-scratch-tmp: the admitted [?for-map]'s kept rows are the arena's
	// (g_st_rows_tab, fused_stmt_tmp.v)
	if g_st_rows_tab && n > 0 {
		mut tr := st_tab_un[int](n)
		mut at := 0
		for part in parts {
			if part.rows.len > 0 {
				unsafe { vmemcpy(&int(tr.data) + at, part.rows.data, part.rows.len * int(sizeof(int))) }
				at += part.rows.len
			}
		}
		return tr
	}
	mut rows := []int{cap: n}
	for part in parts {
		rows << part.rows
	}
	return rows
}

// FsKept is one worker's kept rows over its chunks, or a bail. `ar` (piece 142): the mapping the
// rows lie in, `ar_bytes` long — nil when they are the heap's; fs_kept_free unmaps it.
struct FsKept {
	bail     bool
	rows     []int
	ar       voidptr
	ar_bytes usize
}

// g_fs_kept_arenas counts the mappings selection workers took their arrays from (cx-core-code#309
// piece 142, kept_arena), g_fs_kept_arena_live those not yet released — 0 after every pass
// (fused_kept_arena_test.v). fs_kept_arena_env_off (CX_FUSED_KEPT_ARENA=0) and
// g_fs_kept_arena_off (a test's): the heap's arrays, as before (a measurement reads both).
__global g_fs_kept_arenas = u64(0)
__global g_fs_kept_arena_live = u64(0)
__global g_fs_kept_arena_off = false

const fs_kept_arena_env_off = os.getenv('CX_FUSED_KEPT_ARENA') == '0'

// fs_kept_map answers `bytes` zero bytes of a mapping of the calling worker's own, or nil — the
// switch is off, the system has none to give or is not macOS — and the caller takes heap arrays.
fn fs_kept_map(bytes usize) voidptr {
	$if macos {
		if fs_kept_arena_env_off || g_fs_kept_arena_off || bytes == 0 {
			return unsafe { nil }
		}
		base := unsafe { C.mmap(nil, bytes, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
		if isize(base) == -1 {
			return unsafe { nil }
		}
		stdatomic.add_u64(&g_fs_kept_arenas, 1)
		stdatomic.add_u64(&g_fs_kept_arena_live, 1)
		return base
	} $else {
		return unsafe { nil }
	}
}

// fs_kept_free unmaps the mapping part `k`'s rows lie in (none: nothing); the rows are not read
// again.
fn fs_kept_free(k FsKept) {
	if isnil(k.ar) {
		return
	}
	$if macos {
		unsafe { C.munmap(k.ar, k.ar_bytes) }
		stdatomic.sub_u64(&g_fs_kept_arena_live, 1)
	}
}

// fs_kept_range answers the kept rows of chunks [c_lo, c_hi): one loop over each chunk's rows for
// the first field's [where]s, each later field narrowing the rows still kept (sf_keep_col).
fn fs_kept_range(l &cx.ShapedRecordList, p &SfPlan, cmps []FlCmp, c_lo int, c_hi int) FsKept {
	return fs_kept_range_x(l, p, cmps, c_lo, c_hi, false)
}

// fs_kept_range_x is fs_kept_range; with `own` — a worker of a pass of two or more, whose caller
// copies the rows and calls fs_kept_free — the chunk's row numbers and the range's kept rows lie
// in one mapping of the worker's own (cx-core-code#309 piece 142): room for the longest chunk and
// for every row of the range, address space of which only the pages written become resident.
// Both were heap arrays — large spans every worker of the pass took at once under the heap's
// lock, the first zero-filled, the second grown: of the selection workers' 255 samples in 30
// cold runs of q21 (cell box-p-cea55) 98 waited on that lock, 48 filled zeros, 30 mapped and 28
// judged rows.
fn fs_kept_range_x(l &cx.ShapedRecordList, p &SfPlan, cmps []FlCmp, c_lo int, c_hi int, own bool) FsKept {
	mut rows := []int{}
	mut sel := []int{}
	mut ar := unsafe { nil }
	mut ar_bytes := usize(0)
	if own {
		mut most := 0
		mut all := 0
		for ci in c_lo .. c_hi {
			r := l.chunks[ci].rows
			all += r
			if r > most {
				most = r
			}
		}
		if all > 0 {
			page := usize(16384)
			sel_bytes := (usize(most) * sizeof(int) + page - 1) & ~(page - 1)
			ar_bytes = sel_bytes + ((usize(all) * sizeof(int) + page - 1) & ~(page - 1))
			ar = fs_kept_map(ar_bytes)
			if !isnil(ar) {
				unsafe {
					sel.data = ar
					sel.len = most
					sel.cap = most
					rows.data = voidptr(usize(ar) + sel_bytes)
					rows.len = 0
					rows.cap = all
				}
			}
		}
	}
	lead := fcr_lead(cmps)
	mut rks := []&FcrRank{cap: lead}
	for _ in 0 .. lead {
		rks << &FcrRank{}
	}
	// a dictionary's keep table is made once for the range (fused_dict_tab.v)
	mut sftabs := sf_tabs_of()
	// the range's rows, and those of its chunks read so far (the kept rows' room, below)
	mut total := 0
	for ci in c_lo .. c_hi {
		total += l.chunks[ci].rows
	}
	mut seen := 0
	for ci in c_lo .. c_hi {
		ch := l.chunks[ci]
		if sel.len < ch.rows {
			sel = []int{len: ch.rows}
		}
		ps := unsafe { &int(sel.data) }
		n := fs_keep_chunk(ch, p, cmps, ps, rks, mut sftabs)
		if n < 0 {
			return FsKept{
				bail:     true
				ar:       ar
				ar_bytes: ar_bytes
			}
		}
		row0 := l.starts[ci]
		if fs_kept_direct_off || g_fs_kept_direct_off {
			for k in 0 .. n {
				rows << row0 + unsafe { ps[k] }
			}
		} else {
			// cx-core-code#309: room for the chunk's kept rows — and from the range's second
			// chunk on for the rows its rest would keep at the rate met so far, an eighth over —
			// then the rows written in place and the length set once
			if rows.cap - rows.len < n {
				mut want := rows.len + n
				if seen > 0 && rows.len > 0 {
					est := int(i64(rows.len) * i64(total) / i64(seen))
					if est + est / 8 > want {
						want = est + est / 8
					}
				}
				rows.ensure_cap(want)
			}
			unsafe {
				pr := &int(rows.data) + rows.len
				for k in 0 .. n {
					pr[k] = row0 + ps[k]
				}
				rows.len += n
			}
			g_fs_kept_direct++
		}
		seen += ch.rows
	}
	return FsKept{
		rows:     rows
		ar:       ar
		ar_bytes: ar_bytes
	}
}

// fs_keep_chunk writes the rows of chunk `ch` that every [where] of `p` and every comparison of
// `cmps` keeps into `ps` (room for the chunk's rows), in row order, and answers their number; -1
// when a column is not one the kernels read or a comparison is the walker's to decide. `rks` is
// the range's rank tables of its leading dictionary comparisons (fcr_lead), `sftabs` its keep
// tables (fused_dict_tab.v). One chunk of fs_kept_range, and of fs_pres_range
// (fused_pres_kept.v).
fn fs_keep_chunk(ch &cx.Chunk, p &SfPlan, cmps []FlCmp, ps &int, rks []&FcrRank, mut sftabs SfTabs) int {
	cols := sf_cols_of_t(ch, p, mut sftabs) or { return -1 }
	mut bad := 0
	mut n := ch.rows
	for k in 0 .. cols.len {
		n = sf_keep_col(unsafe { &cols[k] }, ps, n, k == 0, mut &bad)
	}
	if bad != 0 {
		return -1
	}
	n = sf_keep_ors(ch, p, ps, n, cols.len == 0) or { return -1 }
	if cmps.len > 0 {
		// the comparisons, on the rows the [where]s keep (every row when no [where] filled ps)
		if cols.len == 0 && !p.preds.any(it.ors.len > 0 || !isnil(it.lkc) || it.pres != 0) {
			for k in 0 .. n {
				unsafe {
					ps[k] = k
				}
			}
		}
		// cx-core-code#309: the first comparisons of two dictionary text fields, by key
		// (fused_cmp_rank.v), each on the rows the ones before it keep; the rest as before
		mut done := 0
		for done < rks.len {
			m := fcr_keep(ch, unsafe { &cmps[done] }, rks[done], ps, n)
			if m < 0 {
				break
			}
			n = m
			done++
		}
		mut cvs := []FlCmpVec{}
		if done < cmps.len {
			cvs = fl_cmp_vecs(ch, cmps[done..]) or { return -1 }
		}
		mut w := 0
		for t in 0 .. n {
			if cvs.len == 0 {
				w = n
				break
			}
			i := unsafe { ps[t] }
			mut kept := true
			for k in 0 .. cvs.len {
				r := fl_cmp_keeps(unsafe { &cvs[k] }, i)
				if r < 0 {
					return -1
				}
				if r == 0 {
					kept = false
					break
				}
			}
			if kept {
				unsafe {
					ps[w] = i
				}
				w++
			}
		}
		n = w
	}
	return n
}

// g_fs_kept_direct counts the chunks whose kept rows a selection worker wrote in place
// (fused_kept_rows_test.v). fs_kept_direct_off (CX_FUSED_KEPT_DIRECT=0) and g_fs_kept_direct_off
// (a test's): appended a row at a time, as before (cx-core-code#309; a measurement reads both).
__global g_fs_kept_direct = u64(0)
__global g_fs_kept_direct_off = false

const fs_kept_direct_off = os.getenv('CX_FUSED_KEPT_DIRECT') == '0'

// fs_report_inlined is the record of written comprehension `f0` (record `pw`, as plan_run_begin
// made it) from the record `ri` of the comprehension the selection ran, its bindings inlined
// (sb_inline keeps every other clause, in order): each kept clause's and the yield's report, each
// binding a kernel read where named — :field for a field of the row, :lookup for a map read.
fn fs_report_inlined(pw PlanRun, ri PlanRun, f0 cx.ProgramForComp, bind string, keys []string) PlanRun {
	mut out := PlanRun{
		...pw
		fused:   ri.fused
		cores:   ri.cores
		columns: ri.columns
		clauses: pw.clauses.clone()
	}
	if !ri.fused {
		return out
	}
	mut k := 0
	for i, c in f0.clauses {
		if c.kind == .binding {
			e := c.expr or { continue }
			out.set(i, 'kernel', if fl_field_of(e, bind, keys) >= 0 { 'field' } else { 'lookup' })
			continue
		}
		if k < ri.clauses.len - 1 {
			out.clauses[i].ran = ri.clauses[k].ran
			out.clauses[i].kernel = ri.clauses[k].kernel
		}
		k++
	}
	yl := ri.clauses.last()
	out.clauses[out.clauses.len - 1].ran = yl.ran
	out.clauses[out.clauses.len - 1].kernel = yl.kernel
	return out
}

// fs_plan_report fills the plan record (plan_report.v) of a selection: the generator scans the
// list's chunks, each [where] filters on its field's column (:filter, as the filtered sum's), and the
// yield writes the kept rows' fields into the answer's columns (:columns). The columns are the
// [where]s' fields, then the rest of the list's.
fn fs_plan_report(mut pr PlanRun, l &cx.ShapedRecordList, keys []string, preds []SfPred) {
	pr.fused = true
	pr.cores = fused_workers(l.chunks.len)
	pr.set(0, 'kernel', 'scan')
	for i in 0 .. preds.len {
		pr.set(i + 1, 'kernel', sf_pred_kernel(preds[i]))
	}
	pr.set(pr.clauses.len - 1, 'kernel', 'columns')
	mut cols := []string{}
	for pd in preds {
		for pf in sf_pred_fields(pd) {
			if keys[pf] !in cols {
				cols << keys[pf]
			}
		}
	}
	for k in keys {
		if k !in cols {
			cols << k
		}
	}
	pr.columns = cols
}

// fs_field_col answers the column of the field `y` reads of the records `bind` walks when every
// chunk's column of it is int, float, decimal or text with every cell present and valid (the cells
// the walker's `$r.F` reads, cx.Column.cell), or -1.
fn fs_field_col(y cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList) int {
	j := fl_field_of(y, bind, keys)
	if j < 0 {
		return -1
	}
	for ch in l.chunks {
		c := ch.col(j)
		if c.absent_count() != 0 || !c.all_valid() {
			return -1
		}
		k := c.kind()
		st := c.scalar_type()
		if !((k == .integer && st == .int_type) || (k == .float64 && st == .float_type)
			|| (k == .decimal128 && st == .decimal_type)
			|| ((k == .dict || k == .utf8) && st == .string_type)) {
			return -1
		}
	}
	return j
}

// FsOrder is a selection's [order-by] of the records' fields: each key's field and direction — or
// (cx-core-code#272, q02) a lookup's (field -1, its kernel in `exprs`).
struct FsOrder {
	fields []int
	descs  []bool
	exprs  []FlExpr
}

// fs_order_of answers [order-by] clause `c` as fields of the records `bind` walks whose columns hold
// an int, decimal, float or text in every cell (sf_col_kind), or none (a key that is an expression).
fn fs_order_of(c cx.ProgramForClause, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?FsOrder {
	if c.order_keys.len == 0 {
		return none
	}
	if _ := c.pattern {
		return none
	}
	mut fs := []int{cap: c.order_keys.len}
	mut ds := []bool{cap: c.order_keys.len}
	mut xs := []FlExpr{cap: c.order_keys.len}
	for k in c.order_keys {
		if k.direction !in ['', 'asc', 'desc'] {
			return none
		}
		fi := fl_field_of(k.expr, bind, keys)
		if fi < 0 {
			// cx-core-code#272 (q02's [order-by $s.s_acctbal desc $nn …] of bound lookups): a lookup
			// of int, float or text values, read per kept row (fs_order_rows); a miss bails
			fl_get_call(k.expr)?
			x := fl_lookup_of(k.expr, bind, keys, l, []string{}, []FlExpr{}, env)?
			if isnil(x.lk) || x.lk.dec || x.lk.pres || !isnil(x.lk.jk) {
				return none
			}
			fs << -1
			xs << x
		} else {
			sf_col_kind(l, fi)?
			fs << fi
			xs << FlExpr{}
		}
		ds << (k.direction == 'desc')
	}
	return FsOrder{
		fields: fs
		descs:  ds
		exprs:  xs
	}
}

// fs_limit_of answers [limit N] of an int literal N >= 0, or none.
fn fs_limit_of(c cx.ProgramForClause) ?int {
	if _ := c.pattern {
		return none
	}
	e := c.expr or { return none }
	if e !is cx.ProgramLiteral {
		return none
	}
	lit := e as cx.ProgramLiteral
	if lit.kind != .int_lit || lit.data_type() != '' || lit.int_val() < 0 || lit.int_val() > max_int {
		return none
	}
	return int(lit.int_val())
}

struct FsKeyed {
	row  int
	pos  int // the row's place among the kept rows: its typed keys' index
	keys []cx.Node
}

// FsTyped holds an [order-by] key's values when every kept row's value is an int (mode 1) or every
// one a float (mode 2) — sort_num_of's rank 0 or rank 3 — so the sort compares them as
// sort_num_cmp does without a node_compare per comparison; mode 0 keeps the node.
struct FsTyped {
	mode u8
	ints []i64
	flts []f64
}

// fs_typed_key reads key k of the kept rows as one FsTyped.
fn fs_typed_key(keyed []FsKeyed, k int) FsTyped {
	if keyed.len == 0 {
		return FsTyped{}
	}
	mut rank := -2
	mut nums := []SortNum{cap: keyed.len}
	for e in keyed {
		n := e.keys[k]
		if !n.is_scalar_node() {
			return FsTyped{}
		}
		sn := sort_num_of(n) or { return FsTyped{} }
		if sn.rank != 0 && sn.rank != 3 {
			return FsTyped{}
		}
		if rank == -2 {
			rank = sn.rank
		} else if rank != sn.rank {
			return FsTyped{}
		}
		nums << sn
	}
	if rank == 0 {
		return FsTyped{
			mode: 1
			ints: []i64{len: keyed.len, init: nums[index].sn.value.int_value()}
		}
	}
	return FsTyped{
		mode: 2
		flts: []f64{len: keyed.len, init: nums[index].sn.value.float_value()}
	}
}

// fs_keyed_lt is the walker's [order-by] comparator (keyed_lt): a null key last in either
// direction, else node_compare, ties to the next key.
fn fs_keyed_lt(a &FsKeyed, b &FsKeyed, descs []bool, typed []FsTyped) bool {
	for idx in 0 .. descs.len {
		t := typed[idx]
		if t.mode != 0 {
			res := if t.mode == 1 {
				x := t.ints[a.pos]
				y := t.ints[b.pos]
				if x < y {
					-1
				} else if x > y {
					1
				} else {
					0
				}
			} else {
				sort_float_cmp(t.flts[a.pos], t.flts[b.pos])
			}
			if res == 0 {
				continue
			}
			if descs[idx] {
				return res > 0
			}
			return res < 0
		}
		an := order_key_is_null(a.keys[idx])
		bn := order_key_is_null(b.keys[idx])
		if an || bn {
			if an && bn {
				continue
			}
			return bn
		}
		res := node_compare(a.keys[idx], b.keys[idx])
		if res == 0 {
			continue
		}
		if descs[idx] {
			return res > 0
		}
		return res < 0
	}
	return false
}

// fs_order_rows answers the kept `rows` (in row order) sorted as the walker's [order-by] sorts its
// frames — each key the row's cell (cx.Column.cell, the walker's read of the field), a stable merge
// sort (sort_keyed_frames' order: the right item first only when strictly less) — and cut to the
// first `lim` (-1: every row).
// fs_kept_chunk answers the kept rows `rows` of `l` gathered into one chunk, every field in its place,
// when an [order-by] key of `ord` is a lookup and the rows are under a quarter of the list (and fit
// one gather), or none.
fn fs_kept_chunk(l &cx.ShapedRecordList, rows []int, ord FsOrder) ?&cx.Chunk {
	if rows.len == 0 || rows.len > cx.chunk_rows_max || rows.len * 4 >= l.len()
		|| !ord.fields.any(it < 0) {
		return none
	}
	ks := fj_keys(l)?
	mut cols := []&cx.Column{cap: ks.len}
	for f in 0 .. ks.len {
		cols << l.gather_field(f, rows)?
	}
	return cx.chunk_over(ks, cols, rows.len)
}

fn fs_order_rows(l &cx.ShapedRecordList, rows []int, ord FsOrder, lim int) ?[]int {
	mut keyed := []FsKeyed{cap: rows.len}
	mut ci := 0
	// a lookup key's values over the chunk the rows are in (cx-core-code#272), read once a chunk
	mut vecs := []FlVec{len: ord.fields.len}
	mut vci := -1
	// cx-core-code#163 (q02's [order-by $s.s_acctbal desc $nn $s.s_name $p.p_partkey] over a few
	// hundred kept rows of 160k offers): the lookup keys read over the kept rows only, gathered into
	// one chunk, where reading them over each chunk the rows are in read every row of the chunk
	sub := fs_kept_chunk(l, rows, ord) or { &cx.Chunk(unsafe { nil }) }
	if !isnil(sub) {
		for k, fi in ord.fields {
			if fi < 0 {
				vecs[k] = fl_vec(sub, ord.exprs[k])?
				if vecs[k].vk !in [.int_, .float_, .text] {
					return none
				}
			}
		}
		g_fs_ord_kept++
	}
	for p, r in rows {
		for ci + 1 < l.chunks.len && r >= l.starts[ci + 1] {
			ci++
		}
		ch := l.chunks[ci]
		if isnil(sub) && vci != ci && ord.fields.any(it < 0) {
			for k, fi in ord.fields {
				if fi < 0 {
					vecs[k] = fl_vec(ch, ord.exprs[k])?
					if vecs[k].vk !in [.int_, .float_, .text] {
						return none
					}
				}
			}
			vci = ci
		}
		i := r - l.starts[ci]
		vi := if isnil(sub) { i } else { p }
		mut ks := []cx.Node{cap: ord.fields.len}
		for k, fi in ord.fields {
			if fi < 0 {
				if vecs[k].miss.len > 0 && vecs[k].miss[vi] {
					return none
				}
				ks << vecs[k].node(vi)
			} else {
				ks << ch.col(fi).cell(i)
			}
		}
		keyed << FsKeyed{
			row:  r
			pos:  keyed.len
			keys: ks
		}
	}
	if keyed.len > 1 {
		mut typed := []FsTyped{cap: ord.fields.len}
		for k in 0 .. ord.fields.len {
			t := fs_typed_key(keyed, k)
			if t.mode != 0 {
				g_fs_ord_typed_keys++
			}
			typed << t
		}
		mut buf := []FsKeyed{len: keyed.len}
		mut width := 1
		for width < keyed.len {
			mut lo := 0
			for lo < keyed.len {
				mid := if lo + width < keyed.len { lo + width } else { keyed.len }
				hi := if lo + 2 * width < keyed.len { lo + 2 * width } else { keyed.len }
				mut i := lo
				mut j := mid
				mut k := lo
				for i < mid && j < hi {
					if fs_keyed_lt(unsafe { &keyed[j] }, unsafe { &keyed[i] }, ord.descs, typed) {
						buf[k] = keyed[j]
						j++
					} else {
						buf[k] = keyed[i]
						i++
					}
					k++
				}
				for i < mid {
					buf[k] = keyed[i]
					i++
					k++
				}
				for j < hi {
					buf[k] = keyed[j]
					j++
					k++
				}
				lo = hi
			}
			for x in 0 .. keyed.len {
				keyed[x] = buf[x]
			}
			width *= 2
		}
	}
	n := if lim >= 0 && lim < keyed.len { lim } else { keyed.len }
	mut out := []int{cap: n}
	for x in 0 .. n {
		out << keyed[x].row
	}
	return out
}
