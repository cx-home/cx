@[has_globals]
module code

import cx
import os

// fused_join.v — the hash join of the fused pass (cx-core-code#161; cx-core-data
// cx-core-data:spec/02-working/columnar.md §5.4).
//
// A comprehension of two generators over shaped record lists joined by one equality,
//
//   [?for [in $a $x] [in $b $y] [where [= $a.F $b.G]] [yield {k: $a.F, v: $b.v2, …}]]
//
// answers what the walker's nested walk answers — for each record of $x in order, the records of
// $y in order whose G equals its F — through a hash of $y's key column: the build side is hashed
// once, the probe side walks its chunks a column at a time, and each match's indices are kept in
// the walker's order. A yield that is a map literal of the two records' fields is written straight
// into the answer's columns (a shaped record list, the same list to every reader); any other yield
// is evaluated by the evaluator over a frame binding the two records, a batch of matches at a time.
//
// The key columns are plain int or plain string columns on both sides (equality is then the
// key's value, the walker's `=` for those kinds); anything else — another clause, a key of
// another kind, a null key, a filter that is not that one equality — answers false before
// anything is evaluated, and the walker runs the comprehension.

const fused_join_batch = 4096

// fj_direct_off (CX_FUSED_JOIN_DIRECT=0): the probe hashes every key, a direct table or not.
const fj_direct_off = os.getenv('CX_FUSED_JOIN_DIRECT') == '0'

// fj_direct_max_keys: a direct table is built over at most this many keys (four bytes a slot, at
// most four slots a key: 16 MB at most); a build of more keys keeps its hash tables alone.
const fj_direct_max_keys = 1 << 20

// FjOut is one field of a kernel yield: its name, the side (0 = $a, 1 = $b) and the field.
struct FjOut {
	name  string
	side  int
	field int
}

fn fj_list_of(c cx.ProgramForClause, mut env MatchEnv) ?&cx.ShapedRecordList {
	if c.kind != .generator || c.bind == '' || c.bind == '_' {
		return none
	}
	if _ := c.pattern {
		return none
	}
	if _ := c.expr {
		return none
	}
	src := c.source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return none
	}
	v := env.bind_get(sb.name) or { return none }
	return v.shaped_record_list()
}

fn fj_keys(l &cx.ShapedRecordList) ?[]string {
	if l.chunks.len == 0 {
		return none
	}
	mut keys := []string{}
	for e in l.chunks[0].keys() {
		if e.key_type != .string_type {
			return none
		}
		keys << e.key_value.string_value()
	}
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return none
		}
		for i, e in ch.keys() {
			if e.key_type != .string_type || e.key_value.string_value() != keys[i] {
				return none
			}
		}
	}
	return keys
}

// fj_key_kind answers 1 when column `j` is a plain int column in every chunk, 2 when a plain
// string column (dict or utf8), with no null or absent cell; else 0.
fn fj_key_kind(l &cx.ShapedRecordList, j int) int {
	mut kind := 0
	for ch in l.chunks {
		c := ch.col(j)
		if !c.all_valid() {
			return 0
		}
		k := if c.kind() == .integer && c.scalar_type() == .int_type {
			1
		} else if (c.kind() == .dict || c.kind() == .utf8) && c.scalar_type() == .string_type {
			2
		} else {
			0
		}
		if k == 0 || (kind != 0 && k != kind) {
			return 0
		}
		kind = k
	}
	return kind
}

@[inline]
fn fj_text(c &cx.Column, i int) string {
	if c.kind() == .dict {
		d := c.dictionary() or { return '' }
		return d.text_at(c.dict_index(i))
	}
	return c.text_at(i)
}

// fj_name_key reports whether a bare map key is a name (a letter or `_`, then letters, digits,
// `_` and `-`), whose kind is string by its image.
fn fj_name_key(k string) bool {
	if k.len == 0 || !(k[0].is_letter() || k[0] == `_`) {
		return false
	}
	for c in k {
		if !(c.is_letter() || c.is_digit() || c == `_` || c == `-`) {
			return false
		}
	}
	return k != 'true' && k != 'false' && k != 'null'
}

// eval_for_comp_fused_join answers eval_for_comp's value of `f` run as a hash join, and true; or
// false (the walker runs it).
fn eval_for_comp_fused_join(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	if fused_off || g_fused_force_off || f.path.len > 0 || f.outer_form == .map
		|| f.yield_form == .map || f.clauses.len != 3 || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return cx.mk_null(), false
	}
	if _ := f.yield_value {
		return cx.mk_null(), false
	}
	ca := f.clauses[0]
	cb := f.clauses[1]
	cw := f.clauses[2]
	if cw.kind != .filter || ca.bind == cb.bind {
		return cx.mk_null(), false
	}
	la := fj_list_of(ca, mut env) or { return cx.mk_null(), false }
	lb := fj_list_of(cb, mut env) or { return cx.mk_null(), false }
	ka := fj_keys(la) or { return cx.mk_null(), false }
	kb := fj_keys(lb) or { return cx.mk_null(), false }
	// the one equality
	pe := cw.expr or { return cx.mk_null(), false }
	if pe !is cx.ProgramLiteral {
		return cx.mk_null(), false
	}
	pl := pe as cx.ProgramLiteral
	if pl.kind != .cx_element || pl.name() != '=' || pl.items().len != 2 || pl.slots().len != 0
		|| pl.attrs().len != 0 || fused_name_rebound('=', &env) {
		return cx.mk_null(), false
	}
	mut fa := fl_field_of(pl.items()[0], ca.bind, ka)
	mut fb := fl_field_of(pl.items()[1], cb.bind, kb)
	if fa < 0 || fb < 0 {
		fa = fl_field_of(pl.items()[1], ca.bind, ka)
		fb = fl_field_of(pl.items()[0], cb.bind, kb)
	}
	if fa < 0 || fb < 0 {
		return cx.mk_null(), false
	}
	kind := fj_key_kind(la, fa)
	if kind == 0 || fj_key_kind(lb, fb) != kind {
		return cx.mk_null(), false
	}
	if la.len() + lb.len() < fused_min_rows {
		return cx.mk_null(), false
	}
	// a kernel yield: a map literal of the two records' fields
	mut outs := []FjOut{}
	mut kernel := false
	if f.yield is cx.ProgramLiteral {
		yl := f.yield as cx.ProgramLiteral
		if yl.kind == .map_lit && yl.items().len > 0 && !isnil(yl.x()) && yl.x().keys.len == yl.items().len
			&& yl.x().decl_kinds.all(it == '') {
			kernel = true
			mut names := []string{}
			for i, key in yl.x().keys {
				// a name-shaped string key and a field of either record
				kk := if i < yl.x().key_kinds.len { yl.x().key_kinds[i] } else { '' }
				if (kk != '' && kk != 'string') || key == '' || key in names || !fj_name_key(key) {
					kernel = false
					break
				}
				mut side := 0
				mut fi := fl_field_of(yl.items()[i], ca.bind, ka)
				if fi < 0 {
					side = 1
					fi = fl_field_of(yl.items()[i], cb.bind, kb)
				}
				if fi < 0 {
					kernel = false
					break
				}
				names << key
				outs << FjOut{
					name:  key
					side:  side
					field: fi
				}
			}
		}
	}
	// build and probe: the matches in the walker's order, on the workers (cx-core-code#162)
	// cx-core-code#309: of the left rows the [?let]'s one reader keeps, when its leading [where]s
	// read the first list's fields (fused_join_where.v; empty: every row)
	// piece 123 (probe_list): those rows as their list in row order (fj_pre_rows) — no byte a row
	mut keep := []u8{}
	mut krows := []int{}
	mut klist := false
	if kernel {
		if fj_probe_list_on() {
			if rs := fj_pre_rows(la, ka, outs, voidptr(f.clauses.data), &env) {
				krows = unsafe { rs }
				klist = true
			}
		} else {
			keep = fj_pre_keep(la, ka, outs, voidptr(f.clauses.data), &env)
		}
	}
	// cx-core-code#270: every reader a [$count] or a [$sum] of one float field and the right keys a
	// direct table — the count and the sums from the probe on the workers, no match pairs and no
	// column (fj_probe_sums, fused_join_sums.v)
	if kernel && keep.len == 0 && !klist && f.yield_form != .array && la.flags == 0 && lb.flags == 0 {
		if l := fj_sum_probe_route(la, fa, lb, fb, kind, outs, voidptr(f.clauses.data), false) {
			fj_plan_report(mut pr, la, lb, ka, kb, fa, fb, fj_keep_outs(outs, voidptr(f.clauses.data)),
				true)
			g_fused_runs++
			name := if f.outer_form == .array { arr_marker_name } else { '' }
			return cx.mk_shaped_record_list(name, l), true
		}
	}
	mm := fj_hash_join_mx(la, fa, lb, fb, kind, keep, krows, klist)
	if kernel && f.yield_form != .array && la.flags == 0 && lb.flags == 0 {
		// the answer's columns gathered from the two sides at the matches, a chunk at a time
		// cx-core-code#309: only the fields the [?let]'s readers name, when it names them
		// (fused_join_keep.v)
		gouts := fj_keep_outs(outs, voidptr(f.clauses.data))
		// cx-core-code#270: every reader a [$sum] of one field — the sums folded at the matches,
		// no column gathered (fused_join_sum.v)
		if l := fj_sum_route(la, lb, outs, mm, voidptr(f.clauses.data)) {
			fj_plan_report(mut pr, la, lb, ka, kb, fa, fb, gouts, true)
			g_fused_runs++
			name := if f.outer_form == .array { arr_marker_name } else { '' }
			return cx.mk_shaped_record_list(name, l), true
		}
		if l := fj_gather_m(la, lb, gouts, mm) {
			fj_plan_report(mut pr, la, lb, ka, kb, fa, fb, gouts, true)
			g_fused_runs++
			name := if f.outer_form == .array { arr_marker_name } else { '' }
			return cx.mk_shaped_record_list(name, l), true
		}
	}
	ma, mb := mm.flat()
	if kernel {
		sh := cx.mk_map_shape_strings(outs.map(it.name)) or { return cx.mk_null(), false }
		mut b := cx.new_record_list_builder()
		mut vals := []cx.Node{len: outs.len, init: cx.mk_null()}
		for m in 0 .. ma.len {
			cha, ia := la.chunk_of(ma[m])
			chb, ib := lb.chunk_of(mb[m])
			for o, out in outs {
				vals[o] = if out.side == 0 {
					cha.col(out.field).cell(ia)
				} else {
					chb.col(out.field).cell(ib)
				}
			}
			if !b.push_record(cx.mk_shaped_map(sh, vals)) {
				return cx.mk_null(), false
			}
		}
		name := if f.outer_form == .array { arr_marker_name } else { '' }
		l := b.finish()
		if f.yield_form == .array {
			return cx.mk_null(), false
		}
		fj_plan_report(mut pr, la, lb, ka, kb, fa, fb, outs, true)
		g_fused_runs++
		return cx.mk_shaped_record_list(name, l), true
	}
	// the evaluator's yield over each match's frame
	spec := YieldSpec{
		expr:  f.yield
		form:  f.yield_form
	}
	mut frame := env.clone_frame_sharing_closures()
	mut results := []cx.Node{}
	fj_plan_report(mut pr, la, lb, ka, kb, fa, fb, outs, false)
	mut k := 0
	for k < ma.len {
		end := if k + fused_join_batch < ma.len { k + fused_join_batch } else { ma.len }
		mut frames := []MatchEnv{cap: end - k}
		for m in k .. end {
			mut fe := frame.clone_frame_sharing_closures()
			fe.bind_set(ca.bind, la.record(ma[m]))
			fe.bind_set(cb.bind, lb.record(mb[m]))
			frames << fe
		}
		eval_for_buffered_frames(f.clauses, 3, spec, mut frames, mut results) or {
			w := unwrap_guard_err(err)!
			return w, true
		}
		k = end
	}
	g_fused_runs++
	v := for_comp_shape(f, results) or {
		w := unwrap_guard_err(err)!
		return w, true
	}
	return v, true
}

// fj_plan_report fills the plan record (plan_report.v) of the hash join: the first generator
// scans $x's chunks, the second is the build side, the equality probes, and the yield is written
// into the answer's columns (`kernel`) or runs per match (a row kernel). The columns are the ones
// the kernels read, $x's then $y's.
fn fj_plan_report(mut pr PlanRun, la &cx.ShapedRecordList, lb &cx.ShapedRecordList, ka []string, kb []string, fa int, fb int, outs []FjOut, kernel bool) {
	pr.fused = true
	na := fused_workers(la.chunks.len)
	nb := fused_workers(lb.chunks.len)
	pr.cores = if na > nb { na } else { nb }
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'hash-build')
	pr.set(2, 'kernel', 'hash-join')
	if kernel {
		pr.set(3, 'kernel', 'columns')
	} else {
		pr.set(3, 'row-kernel', '')
	}
	mut cols := [ka[fa]]
	for o in outs {
		if kernel && o.side == 0 && ka[o.field] !in cols {
			cols << ka[o.field]
		}
	}
	if kb[fb] !in cols {
		cols << kb[fb]
	}
	for o in outs {
		if kernel && o.side == 1 && kb[o.field] !in cols {
			cols << kb[o.field]
		}
	}
	pr.columns = cols
}

// SjHashed is `[$join a b {on: "k"}]`'s exact form run as the hash join: the two lists and the
// matching pairs in the nested walk's order (each record of `a` in order, the records of `b` in
// order whose k equals its k). ok is false when the kernel declines and the nested walk runs.
struct SjHashed {
	ok bool
	la &cx.ShapedRecordList = unsafe { nil }
	lb &cx.ShapedRecordList = unsafe { nil }
	// the two lists' field names, and the matches as the probe's workers answered them (FjMatches)
	ka []string
	kb []string
	m  FjMatches
}

// pairs answers the matches as the labeled join's pairs (score 1.0, band :match).
fn (h SjHashed) pairs() []SimilarJoinPair {
	ma, mb := h.m.flat()
	mut pairs := []SimilarJoinPair{cap: ma.len}
	for m in 0 .. ma.len {
		pairs << SimilarJoinPair{
			li:    ma[m]
			ri:    mb[m]
			score: 1.0
			band:  'match'
		}
	}
	return pairs
}

// sj_exact_hash runs the exact `$join` on the kernel of the fused pass (columnar.md §5.4, "`[$join
// a b {on: …}]` runs the same kernel"): both sides shaped record lists whose `on` field is a plain
// int column on both or a plain string column on both, with no null or absent cell — the kinds
// whose equality is the key's value, as `nodes_equal` answers it. Anything else declines.
fn sj_exact_hash(a cx.Node, b cx.Node, on cx.Node) SjHashed {
	if fused_off || g_fused_force_off || !on.is_scalar_node()
		|| on.scalar_kind() != cx.ScalarType.string_type {
		return SjHashed{}
	}
	field := cx.scalar_value_str_public(on.scalar_value())
	la := a.shaped_record_list() or { return SjHashed{} }
	lb := b.shaped_record_list() or { return SjHashed{} }
	ka := fj_keys(la) or { return SjHashed{} }
	kb := fj_keys(lb) or { return SjHashed{} }
	fa := ka.index(field)
	fb := kb.index(field)
	if fa < 0 || fb < 0 {
		return SjHashed{}
	}
	kind := fj_key_kind(la, fa)
	if kind == 0 || fj_key_kind(lb, fb) != kind {
		return SjHashed{}
	}
	mm := fj_hash_join_m(la, fa, lb, fb, kind)
	g_fused_runs++
	return SjHashed{
		ok: true
		la: la
		lb: lb
		ka: ka
		kb: kb
		m:  mm
	}
}

// sj_row is record `i` of side `side` (0 = left): read from its list when the join was hashed,
// else the walked rows'.
@[inline]
fn sj_row(h SjHashed, rows []cx.Node, side int, i int) cx.Node {
	if !h.ok {
		return rows[i]
	}
	return if side == 0 { h.la.record(i) } else { h.lb.record(i) }
}

// sj_records_gathered answers `as: :records` of a hashed exact join of type `jtype` (:inner, :semi
// or :anti; similar.md §5.1) as a shaped record list whose columns are gathered from the two lists
// at the matches (cx.ShapedRecordList.gather_field: no record per pair, no map per row, a
// dictionary kept; cx-core-code#164, columnar.md §5.4, §6.1). An :inner record is its left record's
// fields, then its right record's other than the right `on:` fields, a name the left record has
// taking `suffix`, as sj_merge_record writes them; a :semi or :anti record is its left record, one
// per left row with a match (:semi) or with none (:anti), in left order. None — the records path
// then runs — when a list carries propagated flags, a column is of a kind gather_field does not
// gather, two fields would share a name, or nothing matched (the empty answer is the walked one).
// kc (cx-core-code#270): the keep hint's identity when a [?let] bound this call and its readers
// name only some fields (fused_join_keep.v, sj_keep_arm) — only those are gathered
// (fj_keep_outs); nil: every field.
fn sj_records_gathered(h SjHashed, jtype string, rkeys []string, suffix string, kc voidptr) ?&cx.ShapedRecordList {
	if !h.ok || h.la.flags != 0 || h.lb.flags != 0 {
		return none
	}
	mut outs := []FjOut{cap: h.ka.len + h.kb.len}
	for i, k in h.ka {
		outs << FjOut{
			name:  k
			side:  0
			field: i
		}
	}
	if jtype in ['inner', 'left'] {
		if h.m.n == 0 && jtype == 'inner' {
			return none
		}
		for j, k in h.kb {
			if k in rkeys {
				continue
			}
			outs << FjOut{
				name:  if k in h.ka { k + suffix } else { k }
				side:  1
				field: j
			}
		}
		mut seen := map[string]bool{}
		for o in outs {
			if o.name in seen {
				return none
			}
			seen[o.name] = true
		}
		if !isnil(kc) {
			outs = fj_keep_outs(outs, kc)
		}
		if jtype == 'inner' {
			return fj_gather_m(h.la, h.lb, outs, h.m)
		}
		// :left: the matched records, then each left row without a match — its record the left
		// record alone, the right fields absent (the walker's order: the pairs, then the
		// unmatched left rows; similar.md §5.1). Both are gathered from the probe's parts in
		// place: joining the matches into one pair of arrays, and finding the unmatched rows on
		// one thread, copied every match and read every left row after the probe (cx-core-code#164)
		lone := fj_unmatched(h.m, h.la.len())
		if h.m.n + lone.n == 0 {
			return none
		}
		mut chunks := []&cx.Chunk{}
		if h.m.n > 0 {
			matched := fj_gather_m(h.la, h.lb, outs, h.m)?
			chunks << matched.chunks
		}
		if lone.n > 0 {
			rest := fj_gather_on(h.la, h.la, outs, lone, true)?
			chunks << rest.chunks
		}
		return cx.list_of_chunks(chunks)
	}
	// :semi / :anti: the left rows with (without) a match, in left order — the matches are in
	// left order (fj_hash_join), so a row's matches are adjacent
	nl := h.la.len()
	ma, _ := h.m.flat()
	mut rows := []int{cap: if jtype == 'semi' { ma.len } else { nl }}
	mut m := 0
	for li in 0 .. nl {
		mut hit := false
		for m < ma.len && ma[m] == li {
			hit = true
			m++
		}
		if hit == (jtype == 'semi') {
			rows << li
		}
	}
	if rows.len == 0 {
		return none
	}
	if !isnil(kc) {
		outs = fj_keep_outs(outs, kc)
	}
	return fj_gather(h.la, h.la, outs, rows, rows)
}

// ── the hash join on the workers (cx-core-code#162; columnar.md §5.6) ─────────────────────────
//
// The build side is partitioned by the key's hash: worker w hashes, in row order, the rows of $y
// whose key falls in partition w, so each partition holds every row of its keys in order. The
// probe side runs a contiguous range of $x's chunks per worker, each match's indices in row order;
// the ranges' matches are joined in chunk order. The pairs are the one-core pass's, in its order,
// whatever the worker count.

// FjTab is one partition of the build side: an open-addressed hash of its distinct keys, and its
// rows grouped by key — key x's rows, in row order, at rows[off[x] .. off[x + 1]].
struct FjTab {
mut:
	mask  int
	slots []int // text keys: key index + 1; 0 empty
	// integer keys: slot s is the pair islots[2s] (the key), islots[2s + 1] (its index + 1; 0 empty), so a
	// probe step reads one line where slots and a key array were two reads at two places, and a growth
	// reads the old table in order (cx-core-code#164)
	islots []i64
	nint   int // the integer keys held
	skeys  []string
	off    []int
	rows   []int
	// uniq: integer keys each held by one row; then a slot's second word is that row + 1, and off and rows are
	// not built, so a probe reads one line per row where the slot, off and rows were three (cx-core-code#164)
	uniq bool
}

@[inline]
fn fj_hash_int(k i64) u64 {
	mut h := u64(k) * 0x9E3779B97F4A7C15
	h ^= h >> 29
	return h
}

@[inline]
fn fj_hash_text(k string) u64 {
	mut h := u64(14695981039346656037)
	for c in k {
		h = (h ^ u64(c)) * u64(1099511628211)
	}
	return h ^ (h >> 29)
}

@[inline]
fn fj_part_int(k i64, np int) int {
	return int(((u64(k) * u64(0x9E3779B97F4A7C15)) >> 32) % u64(np))
}

@[inline]
fn fj_part_text(k string, np int) int {
	mut h := u64(14695981039346656037)
	for c in k {
		h = (h ^ u64(c)) * u64(1099511628211)
	}
	return int((h >> 16) % u64(np))
}

// find_int / find_text answer key k's index, or -1; add_* answers it, adding it when new.
@[inline]
fn (t &FjTab) find_int(k i64) int {
	mut s := int(fj_hash_int(k) & u64(t.mask))
	unsafe {
		p := &i64(t.islots.data)
		for {
			x := p[2 * s + 1]
			if x == 0 {
				return -1
			}
			if p[2 * s] == k {
				return int(x) - 1
			}
			s = (s + 1) & t.mask
		}
	}
	return -1
}

@[inline]
fn (t &FjTab) find_text(k string) int {
	mut s := int(fj_hash_text(k) & u64(t.mask))
	for {
		x := t.slots[s]
		if x == 0 {
			return -1
		}
		if t.skeys[x - 1] == k {
			return x - 1
		}
		s = (s + 1) & t.mask
	}
	return -1
}

// add_int finds k and, when it is new, writes it in the empty slot its search ended on: one search
// where a find and then a place searched twice.
fn (mut t FjTab) add_int(k i64) int {
	mut s := int(fj_hash_int(k) & u64(t.mask))
	n := t.nint
	unsafe {
		p := &i64(t.islots.data)
		for {
			x := p[2 * s + 1]
			if x == 0 {
				break
			}
			if p[2 * s] == k {
				return int(x) - 1
			}
			s = (s + 1) & t.mask
		}
		p[2 * s] = k
		p[2 * s + 1] = n + 1
	}
	t.nint++
	if t.nint * 2 > t.mask {
		t.grow_int((t.mask + 1) * 2 - 1)
	}
	return n
}

// grow_int grows the integer key table to mask nm (one less than a power of two): the old table read
// in slot order, each key placed again with its index.
fn (mut t FjTab) grow_int(nm int) {
	mut ns := []i64{len: 2 * (nm + 1)}
	unsafe {
		p := &i64(t.islots.data)
		q := &i64(ns.data)
		for s in 0 .. t.mask + 1 {
			x := p[2 * s + 1]
			if x == 0 {
				continue
			}
			k := p[2 * s]
			mut r := int(fj_hash_int(k) & u64(nm))
			for q[2 * r + 1] != 0 {
				r = (r + 1) & nm
			}
			q[2 * r] = k
			q[2 * r + 1] = x
		}
	}
	t.islots = ns
	t.mask = nm
}

fn (mut t FjTab) add_text(k string) int {
	x := t.find_text(k)
	if x >= 0 {
		return x
	}
	n := t.skeys.len
	t.skeys << k.clone()
	t.place(fj_hash_text(k), n)
	return n
}

fn (mut t FjTab) place(h u64, n int) {
	mut s := int(h & u64(t.mask))
	for t.slots[s] != 0 {
		s = (s + 1) & t.mask
	}
	t.slots[s] = n + 1
	if (n + 1) * 2 > t.mask {
		nm := (t.mask + 1) * 2 - 1
		mut ns := []int{len: nm + 1}
		for x in 0 .. n + 1 {
			mut q := int(fj_hash_text(t.skeys[x]) & u64(nm))
			for ns[q] != 0 {
				q = (q + 1) & nm
			}
			ns[q] = x + 1
		}
		t.slots = ns
		t.mask = nm
	}
}

// fj_build builds partition `part` of `np` over $y's field fb: the keys first seen in row order,
// each key's rows in row order. A dictionary text column hashes each entry once.
fn fj_build(lb &cx.ShapedRecordList, fb int, kind int, part int, np int) FjTab {
	mut t := if kind == 1 {
		FjTab{
			mask:   1023
			islots: []i64{len: 2048}
		}
	} else {
		FjTab{
			mask:  1023
			slots: []int{len: 1024}
		}
	}
	// the kept rows are written in place at `n` (rk / rr hold `n` items when the scan ends), the arrays
	// sized once at the partition's share of the rows and an eighth more, where a `<<` per kept row was
	// a call and an 8-byte memmove per item and the doublings copied them again (a fifth of a 1e7-row
	// build's samples, cx-core-code#164)
	mut total := 0
	for ch in lb.chunks {
		total += ch.rows
	}
	est := total / np + total / (8 * np) + 1024
	mut rk := []int{cap: est} // per kept row: its key
	mut rr := []int{cap: est} // per kept row: the row
	unsafe {
		rk.grow_len(est)
		rr.grow_len(est)
	}
	mut n := 0
	mut dkey := []int{} // a dictionary's entry -> key index + 2 (1: not this partition)
	mut dp := voidptr(unsafe { nil })
	mut row := 0
	for ch in lb.chunks {
		c := ch.col(fb)
		if kind == 1 {
			for i in 0 .. ch.rows {
				k := c.int_value(i)
				if np > 1 && fj_part_int(k, np) != part {
					continue
				}
				if n == rk.len {
					fj_room2(mut rk, mut rr)
				}
				x := t.add_int(k)
				unsafe {
					&int(rk.data)[n] = x
					&int(rr.data)[n] = row + i
				}
				n++
			}
			if row == 0 && ch.rows < total && t.nint >= 1024 {
				// the table is sized once, at the first chunk's distinct keys per kept row over the partition's
				// share of the rows, where doubling it from 1,024 slots placed every key again at each growth
				// (cx-core-code#164); a share of few keys keeps its small table
				want := int(i64(t.nint) * i64(total / np) / i64(n))
				mut sz := t.mask + 1
				for sz < 2 * want + 2 {
					sz *= 2
				}
				if sz > t.mask + 1 {
					t.grow_int(sz - 1)
				}
			}
		} else if c.kind() == .dict {
			d := c.dictionary() or { return t }
			if d.values_ptr() != dp {
				dp = d.values_ptr()
				dkey = []int{}
			}
			for dkey.len < d.len() {
				dkey << 0
			}
			for i in 0 .. ch.rows {
				ix := c.dict_index(i)
				mut x := dkey[ix]
				if x == 0 {
					k := d.text_at(ix)
					x = if np > 1 && fj_part_text(k, np) != part { 1 } else { t.add_text(k) + 2 }
					dkey[ix] = x
				}
				if x == 1 {
					continue
				}
				if n == rk.len {
					fj_room2(mut rk, mut rr)
				}
				unsafe {
					&int(rk.data)[n] = x - 2
					&int(rr.data)[n] = row + i
				}
				n++
			}
		} else {
			for i in 0 .. ch.rows {
				k := c.text_at(i)
				if np > 1 && fj_part_text(k, np) != part {
					continue
				}
				if n == rk.len {
					fj_room2(mut rk, mut rr)
				}
				x := t.add_text(k)
				unsafe {
					&int(rk.data)[n] = x
					&int(rr.data)[n] = row + i
				}
				n++
			}
		}
		row += ch.rows
	}
	unsafe {
		rk.trim(n)
		rr.trim(n)
	}
	fj_build_finish(mut t, kind, rk, rr)
	return t
}

// fj_build_finish builds the table's rows: rk[q] is kept row q's key index, rr[q] the row, in row
// order. Integer keys each held by one row put the row in the key's slot (FjTab.uniq); otherwise
// off and rows list each key's rows in row order.
fn fj_build_finish(mut t FjTab, kind int, rk []int, rr []int) {
	n := rk.len
	if kind == 1 && t.nint == n {
		// every key holds one row (FjTab.uniq): key index x is kept row x, so its slot's second word becomes
		// rr[x] + 1, and off and rows are not built
		unsafe {
			p := &i64(t.islots.data)
			for s in 0 .. t.mask + 1 {
				x := p[2 * s + 1]
				if x != 0 {
					p[2 * s + 1] = i64(rr[int(x) - 1]) + 1
				}
			}
		}
		t.uniq = true
		return
	}
	nk := if kind == 1 { t.nint } else { t.skeys.len }
	t.off = []int{len: nk + 1}
	for x in rk {
		t.off[x + 1]++
	}
	for x in 0 .. nk {
		t.off[x + 1] += t.off[x]
	}
	mut cur := t.off[..nk].clone()
	t.rows = []int{len: rr.len}
	for q, x in rk {
		t.rows[cur[x]] = rr[q]
		cur[x]++
	}
}

// FjIntScatter is the right side's integer (key, row) pairs by partition: keys[p] and rows[p] are
// partition p's pairs, in row order.
struct FjIntScatter {
	keys [][]i64
	rows [][]int
}

// fj_scatter_int scatters $y's integer field fb into `np` partitions (fj_part_int) on `np` workers, a
// contiguous run of chunks each: each worker counts its rows' partitions, then writes each pair at
// its partition's offset for that worker — worker w's pairs of partition p follow worker w-1's, so a
// partition's pairs are in row order. Each row's key is read twice in all, where building every
// partition from the whole side read each key once per partition (cx-core-code#164).
fn fj_scatter_int(lb &cx.ShapedRecordList, fb int, np int) FjIntScatter {
	nc := lb.chunks.len
	mut counts := [][]int{len: np}
	fw_run_pass(np, fn [lb, fb, np, nc, mut counts] (w int) {
		counts[w] = fj_scatter_count(lb, fb, np, nc * w / np, nc * (w + 1) / np)
	})
	// at[w * np + p]: where worker w writes its first pair of partition p
	mut at := []int{len: np * np}
	mut keys := [][]i64{cap: np}
	mut rows := [][]int{cap: np}
	for p in 0 .. np {
		mut sz := 0
		for w in 0 .. np {
			at[w * np + p] = sz
			sz += counts[w][p]
		}
		mut k := []i64{cap: sz}
		mut r := []int{cap: sz}
		unsafe {
			k.grow_len(sz)
			r.grow_len(sz)
		}
		keys << k
		rows << r
	}
	mut kp := []voidptr{cap: np}
	mut rp := []voidptr{cap: np}
	for p in 0 .. np {
		kp << keys[p].data
		rp << rows[p].data
	}
	fw_run_pass(np, fn [lb, fb, np, nc, kp, rp, at] (w int) {
		fj_scatter_write(lb, fb, np, nc * w / np, nc * (w + 1) / np, kp, rp, at[w * np..(w + 1) * np].clone())
	})
	return FjIntScatter{
		keys: keys
		rows: rows
	}
}

// fj_scatter_count answers how many rows of chunks c_lo .. c_hi fall in each of `np` partitions.
fn fj_scatter_count(lb &cx.ShapedRecordList, fb int, np int, c_lo int, c_hi int) []int {
	mut cnt := []int{len: np}
	for chi in c_lo .. c_hi {
		ch := lb.chunks[chi]
		c := ch.col(fb)
		for i in 0 .. ch.rows {
			cnt[fj_part_int(c.int_value(i), np)]++
		}
	}
	return cnt
}

// fj_scatter_write writes the (key, row) pairs of chunks c_lo .. c_hi into their partitions' arrays
// (kp[p], rp[p]) from offsets at[p] on: the slots fj_scatter_count counted, no other worker's.
fn fj_scatter_write(lb &cx.ShapedRecordList, fb int, np int, c_lo int, c_hi int, kp []voidptr, rp []voidptr, at []int) {
	mut pos := at.clone()
	mut row := 0
	for chi in 0 .. c_lo {
		row += lb.chunks[chi].rows
	}
	for chi in c_lo .. c_hi {
		ch := lb.chunks[chi]
		c := ch.col(fb)
		for i in 0 .. ch.rows {
			k := c.int_value(i)
			p := fj_part_int(k, np)
			q := pos[p]
			unsafe {
				&i64(kp[p])[q] = k
				&int(rp[p])[q] = row + i
			}
			pos[p] = q + 1
		}
		row += ch.rows
	}
}

// fj_build_int builds one partition's table from its pairs (keys[q], rows[q]), in row order: the keys
// first seen in row order, each key's rows in row order, as fj_build answers. The table is sized
// once, at the first 65,536 pairs' distinct keys per pair over all the pairs (a share of few keys
// keeps its small table).
fn fj_build_int(keys []i64, rows []int, presize bool) FjTab {
	n := keys.len
	// cx-core-code#309 piece 91 (build_presize): a partition of under 65,536 pairs has at most that
	// many distinct keys, so its table is sized once — twice its pairs and more, never grown (it was
	// doubled from 1,024 slots, every key placed again at each doubling: TPC-H q14's part table,
	// grow_int 161 of fj_build_int's 220 samples). A key's index is its order of arrival, whatever
	// the table's size, so every match is the one it was.
	mut m0 := 1023
	if presize && n < 65536 {
		mut sz := 1024
		for sz < 2 * n + 2 {
			sz *= 2
		}
		m0 = sz - 1
	}
	mut t := FjTab{
		mask:   m0
		islots: []i64{len: 2 * (m0 + 1)}
	}
	mut rk := []int{cap: n}
	unsafe {
		rk.grow_len(n)
	}
	first := if n < 65536 { n } else { 65536 }
	for q in 0 .. n {
		x := t.add_int(keys[q])
		unsafe {
			&int(rk.data)[q] = x
		}
		if q + 1 == first && first < n && t.nint >= 1024 {
			want := int(i64(t.nint) * i64(n) / i64(first))
			mut sz := t.mask + 1
			for sz < 2 * want + 2 {
				sz *= 2
			}
			if sz > t.mask + 1 {
				t.grow_int(sz - 1)
			}
		}
	}
	fj_build_finish(mut t, 1, rk, rows)
	return t
}

// fj_room2 doubles the build's kept-row arrays rk and rr, the items written so far kept; the cells
// past them are not zeroed — the scan writes each before its count reaches it.
fn fj_room2(mut rk []int, mut rr []int) {
	g := if rk.len < 1024 { 1024 } else { rk.len }
	unsafe {
		rk.grow_len(g)
		rr.grow_len(g)
	}
}

// FjDirect is a direct table over the right side's integer keys when they are few and dense (H2O's
// small and medium tables): entry k - lo is 0 (no key k) or v << 8 | w, w the key's partition and v
// its slot's second word there (the key's index + 1, or its one row + 1 when the partition is uniq).
// A probe reads one entry where it hashed the key and walked the partition's slots (cx-core-code#270).
struct FjDirect {
	lo  i64
	n   int
	tab []u32
}

// g_fj_direct_par counts the direct tables made on the workers (cx-core-code#309 piece 112,
// fused_join_direct_par_test.v). fj_direct_par_env_off (CX_FUSED_JOIN_DIRECT_PAR=0) and
// g_fj_direct_par_off (a test's): both walks on the caller's thread, as before (a measurement
// reads both); g_fj_direct_par_min (a test's): the least keys for the workers, else
// fj_direct_par_min_keys. (The globals are fused_join_keep.v's.)
const fj_direct_par_env_off = os.getenv('CX_FUSED_JOIN_DIRECT_PAR') == '0'
const fj_direct_par_min_keys = 16384

// FjDirRange is one walk's read of the builds' keys: their least and greatest, and whether a
// slot's second word does not fit 24 bits (no direct table then).
struct FjDirRange {
mut:
	lo  i64 = max_i64
	hi  i64 = min_i64
	big bool
}

// fj_direct_range reads part w of t of every build's slots: the keys' range (fj_direct's first walk).
@[direct_array_access]
fn fj_direct_range(builds []FjTab, w int, t int) FjDirRange {
	mut r := FjDirRange{}
	for b in builds {
		m := i64(b.mask) + 1
		unsafe {
			p := &i64(b.islots.data)
			for s in int(m * w / t) .. int(m * (w + 1) / t) {
				if p[2 * s + 1] != 0 {
					k := p[2 * s]
					r.lo = if k < r.lo { k } else { r.lo }
					r.hi = if k > r.hi { k } else { r.hi }
					if p[2 * s + 1] >= (i64(1) << 24) {
						r.big = true
						return r
					}
				}
			}
		}
	}
	return r
}

// fj_direct_fill writes the entries of the keys in part w of t of every build's slots into the
// direct table pt (entry k - lo: the slot's second word << 8 | the build): a key is one slot's,
// so no two parts write one entry (fj_direct's second walk).
@[direct_array_access]
fn fj_direct_fill(builds []FjTab, w int, t int, lo i64, pt &u32) {
	for bi, b in builds {
		m := i64(b.mask) + 1
		unsafe {
			p := &i64(b.islots.data)
			for s in int(m * w / t) .. int(m * (w + 1) / t) {
				v := p[2 * s + 1]
				if v != 0 {
					pt[int(u64(p[2 * s]) - u64(lo))] = (u32(v) << 8) | u32(bi)
				}
			}
		}
	}
}

// fj_direct answers the direct table of the builds' integer keys, or an empty one (n 0) when the keys
// are many, spread over more than four slots a key, or a value does not fit 24 bits.
fn fj_direct(builds []FjTab) FjDirect {
	if fj_direct_off || builds.len > 255 {
		return FjDirect{}
	}
	mut nk := 0
	for b in builds {
		nk += b.nint
	}
	if nk == 0 || nk > fj_direct_max_keys {
		return FjDirect{}
	}
	mut lo := i64(max_i64)
	mut hi := i64(min_i64)
	// cx-core-code#309 piece 112 (direct_par): many keys — the two walks of the partitions' slots
	// on the workers, a range of every partition's slots each (q14's 200,000 part keys: both
	// walks were the caller's, 65 of its 180 samples)
	pmin := if g_fj_direct_par_min > 0 { g_fj_direct_par_min } else { fj_direct_par_min_keys }
	t := if fj_direct_par_env_off || g_fj_direct_par_off || nk < pmin {
		1
	} else {
		fused_workers(nk / pmin + 1)
	}
	if t > 1 {
		mut rs := []FjDirRange{len: t}
		pr := unsafe { &FjDirRange(rs.data) }
		fw_run(t, fn [builds, pr, t] (w int) {
			unsafe {
				pr[w] = fj_direct_range(builds, w, t)
			}
		})
		for r in rs {
			if r.big {
				return FjDirect{}
			}
			lo = if r.lo < lo { r.lo } else { lo }
			hi = if r.hi > hi { r.hi } else { hi }
		}
	} else {
		r := fj_direct_range(builds, 0, 1)
		if r.big {
			return FjDirect{}
		}
		lo = r.lo
		hi = r.hi
	}
	span := u64(hi) - u64(lo) // hi - lo, exact as unsigned
	if span >= u64(4 * nk + 64) {
		return FjDirect{}
	}
	n := int(span) + 1
	mut tab := []u32{len: n}
	pt := unsafe { &u32(tab.data) }
	if t > 1 {
		fw_run(t, fn [builds, pt, lo, t] (w int) {
			fj_direct_fill(builds, w, t, lo, pt)
		})
		g_fj_direct_par++
	} else {
		fj_direct_fill(builds, 0, 1, lo, pt)
	}
	return FjDirect{
		lo:  lo
		n:   n
		tab: tab
	}
}

struct FjProbe {
mut:
	ma []int
	mb []int
}

fn fj_probe(la &cx.ShapedRecordList, fa int, kind int, builds []FjTab, dir &FjDirect, c_lo int, c_hi int, row0 int, keep &u8, kr &int, nkr int) FjProbe {
	np := builds.len
	mut pr := FjProbe{}
	mut row := row0
	// the matches are written in place at `n` (pr.ma / pr.mb hold `n` items when the probe ends):
	// a `<<` per match was a call and an 8-byte memmove per item, two fifths of the probe's samples
	// in a 9M-match join (cx-core-code#164)
	mut n := 0
	mut dkey := []int{} // a dictionary's entry -> (partition, key) + 1, or -1 when no match
	mut dpart := []int{}
	mut dp := voidptr(unsafe { nil })
	// piece 123 (probe_list): the kept rows as their list kr[0 .. nkr) in row order (nkr -1: no
	// list) — the range's first by halving, then each chunk's rows from there
	klist := nkr >= 0
	mut kc := if klist { fj_rows_from(kr, nkr, row0) } else { 0 }
	mut kbase := &int(unsafe { nil })
	kidx_on := !klist && !isnil(keep) && fj_probe_rows_on()
	mut kidx := []int{}
	for chi in c_lo .. c_hi {
		ch := la.chunks[chi]
		c := ch.col(fa)
		is_dict := kind == 2 && c.kind() == .dict
		mut d := &cx.Column(unsafe { nil })
		if is_dict {
			d = c.dictionary() or {
				unsafe {
					pr.ma.trim(n)
					pr.mb.trim(n)
				}
				return pr
			}
			if d.values_ptr() != dp {
				dp = d.values_ptr()
				dkey = []int{}
				dpart = []int{}
			}
			for dkey.len < d.len() {
				dkey << 0
				dpart << 0
			}
		}
		// the direct table's probe: the chunk's integers read where they are (an 8- or 4-byte column)
		pv8 := if kind == 1 && dir.n > 0 && c.width() == 8 { &i64(c.values_ptr()) } else { &i64(unsafe { nil }) }
		pv4 := if kind == 1 && dir.n > 0 && c.width() == 4 { &i32(c.values_ptr()) } else { &i32(unsafe { nil }) }
		// cx-core-code#309 piece 92 (probe_rows): the rows the join's one reader keeps
		// (fj_pre_keep) found eight bytes a read and walked in row order — every row's byte was
		// read to find them (TPC-H q14: 6 million for one month)
		mut nr := ch.rows
		if klist {
			lim := row + ch.rows
			mut e := kc
			unsafe {
				kbase = kr + kc
				for e < nkr && kr[e] < lim {
					e++
				}
			}
			nr = e - kc
			kc = e
		} else if kidx_on {
			if kidx.len < ch.rows {
				kidx = []int{len: ch.rows}
			}
			nr = fj_keep_rows(keep, row, ch.rows, mut kidx)
		}
		for ii in 0 .. nr {
			i := if klist { unsafe { kbase[ii] } - row } else if kidx_on { kidx[ii] } else { ii }
			// a row the join's one reader drops (fj_pre_keep): probed for nothing
			if !klist && !kidx_on && !isnil(keep) && unsafe { keep[row + i] } == 0 {
				continue
			}
			mut w := 0
			mut x := -1
			if kind == 1 && dir.n > 0 {
				k := if !isnil(pv8) {
					unsafe { pv8[i] }
				} else if !isnil(pv4) {
					i64(unsafe { pv4[i] })
				} else {
					c.int_value(i)
				}
				dk := u64(k) - u64(dir.lo)
				if dk >= u64(dir.n) {
					continue
				}
				e := unsafe { &u32(dir.tab.data)[int(dk)] }
				if e == 0 {
					continue
				}
				w = int(e & 255)
				x = int(e >> 8) - 1
				if builds[w].uniq {
					if n == pr.ma.len {
						fj_room(mut pr, n + 1)
					}
					unsafe {
						&int(pr.ma.data)[n] = row + i
						&int(pr.mb.data)[n] = x
					}
					n++
					continue
				}
			} else if kind == 1 {
				k := c.int_value(i)
				w = if np > 1 { fj_part_int(k, np) } else { 0 }
				x = builds[w].find_int(k)
				if x >= 0 && builds[w].uniq {
					// x is the key's one row (FjTab.uniq)
					if n == pr.ma.len {
						fj_room(mut pr, n + 1)
					}
					unsafe {
						&int(pr.ma.data)[n] = row + i
						&int(pr.mb.data)[n] = x
					}
					n++
					continue
				}
			} else if is_dict {
				ix := c.dict_index(i)
				if dkey[ix] == 0 {
					k := d.text_at(ix)
					pw := if np > 1 { fj_part_text(k, np) } else { 0 }
					fx := builds[pw].find_text(k)
					dkey[ix] = if fx < 0 { -1 } else { fx + 1 }
					dpart[ix] = pw
				}
				if dkey[ix] < 0 {
					continue
				}
				w = dpart[ix]
				x = dkey[ix] - 1
			} else {
				k := c.text_at(i)
				w = if np > 1 { fj_part_text(k, np) } else { 0 }
				x = builds[w].find_text(k)
			}
			if x < 0 {
				continue
			}
			b := &builds[w]
			lo := b.off[x]
			m := b.off[x + 1] - lo
			if n + m > pr.ma.len {
				fj_room(mut pr, n + m)
			}
			unsafe {
				pa := &int(pr.ma.data)
				pb := &int(pr.mb.data)
				src := &int(b.rows.data)
				for t in 0 .. m {
					pa[n + t] = row + i
					pb[n + t] = src[lo + t]
				}
			}
			n += m
		}
		if chi == c_lo && chi + 1 < c_hi && ch.rows > 0 {
			// the match arrays are sized once, at the first chunk's matches per row over the range's
			// rows and an eighth more, where doubling them copied each a second time on the workers
			// (7 % of a 9M-match join's samples, cx-core-code#164); a range that matches nothing
			// reserves nothing
			mut nrows := 0
			for k in c_lo .. c_hi {
				nrows += la.chunks[k].rows
			}
			est := int(i64(n) * i64(nrows) / i64(ch.rows))
			if est + est / 8 > pr.ma.len {
				fj_room(mut pr, est + est / 8)
			}
		}
		row += ch.rows
	}
	unsafe {
		pr.ma.trim(n)
		pr.mb.trim(n)
	}
	return pr
}

// fj_room grows the probe's match arrays to at least `want` items (twice their length when that is
// more), the items written so far kept; the cells past them are not zeroed — the probe writes each
// before its length reaches it.
fn fj_room(mut pr FjProbe, want int) {
	mut g := if pr.ma.len * 2 > want { pr.ma.len * 2 } else { want }
	if g < 1024 {
		g = 1024
	}
	unsafe {
		pr.ma.grow_len(g - pr.ma.len)
		pr.mb.grow_len(g - pr.mb.len)
	}
}

// FjMatches is the hash join's matches as the probe's workers answered them, in order: part p
// holds matches offs[p] .. offs[p+1]. The kernel's gather reads the parts in place (slice); flat
// joins them into one pair of arrays for the walks that read the matches one by one. Joining them
// for the gather copied every match on one thread after the probe (cx-core-code#164).
struct FjMatches {
	parts []FjProbe
	offs  []int
	n     int
	// left rows rows[p] .. rows[p+1] are part p's (the probe's), when the probe answered them;
	// empty otherwise (fj_matches_of)
	rows []int
}

// fj_matches_of is the one-part FjMatches of the matches ma, mb.
fn fj_matches_of(ma []int, mb []int) FjMatches {
	return FjMatches{
		parts: [FjProbe{
			ma: ma
			mb: mb
		}]
		offs:  [0, ma.len]
		n:     ma.len
	}
}

// flat answers the matches as one pair of arrays: left row ma[m] with right row mb[m].
fn (m FjMatches) flat() ([]int, []int) {
	if m.parts.len == 1 {
		return m.parts[0].ma, m.parts[0].mb
	}
	mut ma := []int{cap: m.n}
	mut mb := []int{cap: m.n}
	for pt in m.parts {
		ma << pt.ma
		mb << pt.mb
	}
	return ma, mb
}

// slice answers side `side`'s rows (0: left) of matches lo .. hi: the part's own array when one
// part holds them all, else a copy of the pieces of the parts it spans.
fn (m FjMatches) slice(side int, lo int, hi int) []int {
	mut p := 0
	for p + 1 < m.parts.len && m.offs[p + 1] <= lo {
		p++
	}
	if hi <= m.offs[p + 1] {
		a := if side == 0 { m.parts[p].ma } else { m.parts[p].mb }
		return a[lo - m.offs[p]..hi - m.offs[p]]
	}
	mut out := []int{cap: hi - lo}
	mut at := lo
	for at < hi {
		for m.offs[p + 1] <= at {
			p++
		}
		end := if hi < m.offs[p + 1] { hi } else { m.offs[p + 1] }
		a := if side == 0 { m.parts[p].ma } else { m.parts[p].mb }
		out << a[at - m.offs[p]..end - m.offs[p]]
		at = end
	}
	return out
}

// fj_hash_join answers the matches of $x's field fa against $y's field fb (both of key kind
// `kind`): for each row of $x in order, the rows of $y in order whose key equals its key.
fn fj_hash_join(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int) ([]int, []int) {
	return fj_hash_join_m(la, fa, lb, fb, kind).flat()
}

// fj_hash_join_m is fj_hash_join's matches as the probe's workers answered them.
fn fj_hash_join_m(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int) FjMatches {
	return fj_hash_join_mk(la, fa, lb, fb, kind, []u8{})
}

// fj_hash_join_mk is fj_hash_join_m over the left rows `keep` marks (a byte a row of `la`, 1 kept;
// empty: every row): a row not kept is probed for nothing and matches nothing.
fn fj_hash_join_mk(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int, keep []u8) FjMatches {
	return fj_hash_join_mx(la, fa, lb, fb, kind, keep, []int{}, false)
}

// fj_builds_of builds the right side's tables of a hash join — one, or a partition a worker of the
// probe's — and its direct table when the keys allow one (fj_hash_join_mx, fj_probe_sums).
fn fj_builds_of(lb &cx.ShapedRecordList, fb int, kind int) ([]FjTab, FjDirect) {
	nb := fused_workers(lb.chunks.len)
	mut builds := []FjTab{}
	// cx-core-code#309 piece 115 (direct_first, fused_join_first.v): keys held once and dense — the
	// direct table read from the key column, no partition built
	mut dir := if kind == 1 { fj_direct_first(lb, fb) } else { FjDirect{} }
	if dir.n > 0 {
		builds << FjTab{
			uniq: true
		}
		g_fj_direct_first++
	} else if nb == 1 {
		builds << fj_build(lb, fb, kind, 0, 1)
	} else if kind == 1 {
		// integer keys: the right side's (key, row) pairs scattered once into their partitions, each
		// partition's table then built from its own pairs (fj_scatter_int)
		sc := fj_scatter_int(lb, fb, nb)
		// piece 91 (build_presize): a partition of few pairs sized once (counted here, on this thread)
		pz := !fj_build_presize_env_off && !g_fj_build_presize_off
		for w in 0 .. nb {
			if pz && sc.keys[w].len < 65536 {
				g_fj_build_presized++
			}
		}
		builds = []FjTab{len: nb}
		fw_run_pass(nb, fn [sc, pz, mut builds] (w int) {
			builds[w] = fj_build_int(sc.keys[w], sc.rows[w], pz)
		})
	} else {
		builds = []FjTab{len: nb}
		fw_run_pass(nb, fn [lb, fb, kind, nb, mut builds] (w int) {
			builds[w] = fj_build(lb, fb, kind, w, nb)
		})
	}
	if kind == 1 && dir.n == 0 {
		dir = fj_direct(builds)
	}
	return builds, dir
}

// fj_hash_join_mx is fj_hash_join_mk, or with `klist` the same over the left rows `krows` lists in
// row order (piece 123, probe_list: the kept rows as fs_kept_rows answered them; an empty list
// keeps no row).
fn fj_hash_join_mx(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int, keep []u8, krows []int, klist bool) FjMatches {
	// kr / nkr: the kept rows' list and its length; nkr -1: no list
	kr := if klist && krows.len > 0 { unsafe { &int(krows.data) } } else { &int(unsafe { nil }) }
	nkr := if klist { krows.len } else { -1 }
	if klist {
		g_fj_probe_list++
	}
	mut kp := &u8(unsafe { nil })
	if keep.len == la.len() && keep.len > 0 {
		kp = unsafe { &u8(keep.data) }
	}
	builds, dir := fj_builds_of(lb, fb, kind)
	if dir.n > 0 {
		g_fj_direct++
	}
	np := fused_workers(la.chunks.len)
	if (!isnil(kp) || klist) && fj_probe_rows_on() {
		g_fj_probe_rows++
	}
	if np == 1 {
		pr := fj_probe(la, fa, kind, builds, &dir, 0, la.chunks.len, 0, kp, kr, nkr)
		return FjMatches{
			parts: [pr]
			offs:  [0, pr.ma.len]
			n:     pr.ma.len
			rows:  [0, la.len()]
		}
	}
	mut rows := []int{cap: np + 1}
	mut row0 := 0
	mut lo := 0
	for k in 0 .. np {
		hi := la.chunks.len * (k + 1) / np
		rows << row0
		for c in lo .. hi {
			row0 += la.chunks[c].rows
		}
		lo = hi
	}
	rows << row0
	// piece 78 (pool): the kept workers (fused_pool.v)
	mut parts := []FjProbe{len: np}
	jpp := unsafe { &FjProbe(parts.data) }
	nla := la.chunks.len
	dp := &dir
	fw_run(np, fn [la, fa, kind, builds, dp, nla, np, rows, kp, kr, nkr, jpp] (k int) {
		unsafe {
			jpp[k] = fj_probe(la, fa, kind, builds, dp, nla * k / np, nla * (k + 1) / np, rows[k], kp, kr, nkr)
		}
	})
	mut offs := []int{cap: parts.len + 1}
	offs << 0
	for pt in parts {
		offs << offs[offs.len - 1] + pt.ma.len
	}
	return FjMatches{
		parts: parts
		offs:  offs
		n:     offs[parts.len]
		rows:  rows
	}
}

// fj_gather answers the kernel yield's list: each field's column gathered from its side at the
// matches (cx.ShapedRecordList.gather_field: no node per cell, a dictionary kept), or none when a
// field's column is of a kind it does not gather. The answer's chunks are gathered on the workers,
// a contiguous run of chunks each (cx-core-code#164): chunk k holds matches k*chunk_rows_max ..,
// whatever the worker count, so the list is the one-core gather's.
fn fj_gather(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, outs []FjOut, ma []int, mb []int) ?&cx.ShapedRecordList {
	return fj_gather_on(la, lb, outs, fj_matches_of(ma, mb), false)
}

// fj_gather_m is fj_gather over the matches as the probe's workers answered them.
fn fj_gather_m(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, outs []FjOut, m FjMatches) ?&cx.ShapedRecordList {
	return fj_gather_on(la, lb, outs, m, false)
}

// fj_unmatched answers the left rows of `nl` without a match in `m`, in left order, as matches of
// each row with itself: with `absent`, fj_gather_on answers their records, the left columns
// gathered and each right one cx.column_absent (a :left join's unmatched rows): one part per probe part, each found
// on its own worker over that part's left rows — a part's matches are of its own rows, in left
// order (fj_probe). Matches the probe did not answer (no rows) are read as one part of rows 0 .. nl.
fn fj_unmatched(m FjMatches, nl int) FjMatches {
	if m.rows.len != m.parts.len + 1 {
		ma, _ := m.flat()
		lone := fj_unmatched_part(ma, 0, nl)
		return fj_matches_of(lone.ma, lone.mb)
	}
	np := m.parts.len
	mut parts := []FjProbe{cap: np}
	if np == 1 {
		parts << fj_unmatched_part(m.parts[0].ma, m.rows[0], m.rows[1])
	} else {
		parts = []FjProbe{len: np}
		fw_run_pass(np, fn [m, mut parts] (p int) {
			parts[p] = fj_unmatched_part(m.parts[p].ma, m.rows[p], m.rows[p + 1])
		})
	}
	mut offs := []int{cap: np + 1}
	offs << 0
	for pt in parts {
		offs << offs[offs.len - 1] + pt.ma.len
	}
	return FjMatches{
		parts: parts
		offs:  offs
		n:     offs[np]
	}
}

// fj_unmatched_part answers the rows lo .. hi that `ma` (their matches' left rows, ascending)
// does not hold, ascending, as both sides of a part: counted first, then written in place into
// an array of that length (a `<<` per row was a call and a memmove each).
fn fj_unmatched_part(ma []int, lo int, hi int) FjProbe {
	mut held := 0
	for i in 0 .. ma.len {
		if i == 0 || ma[i] != ma[i - 1] {
			held++
		}
	}
	mut lone := []int{len: hi - lo - held}
	mut n := 0
	mut m := 0
	for li in lo .. hi {
		if m < ma.len && ma[m] == li {
			for m < ma.len && ma[m] == li {
				m++
			}
			continue
		}
		lone[n] = li
		n++
	}
	return FjProbe{
		ma: lone
		mb: lone
	}
}

// cx-core-code#309 piece 149 (gather_fields): an answer of fewer chunks than workers gathers a
// (chunk, field) a worker (fj_gather_fields) — TPC-H q14's ~75,000 matches are two chunks, and two
// workers gathered their four fields one after another (box-1 prof-cea80: cx__gather_scatter on two
// threads under fj_gather_chunks, gather_field_by 25 of the join's 41 caller samples).
// g_fj_gather_fields counts the answers so gathered (fused_join_gather_fields_test.v);
// fj_gather_fields_env_off (CX_FUSED_GATHER_FIELDS=0) and g_fj_gather_fields_off (a test's): a
// chunk a worker, as before.
__global g_fj_gather_fields = u64(0)
__global g_fj_gather_fields_off = false

const fj_gather_fields_env_off = os.getenv('CX_FUSED_GATHER_FIELDS') == '0'

fn fj_gather_on(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, outs []FjOut, m FjMatches, absent bool) ?&cx.ShapedRecordList {
	nch := (m.n + cx.chunk_rows_max - 1) / cx.chunk_rows_max
	nw := fused_workers(nch)
	mut chunks := []&cx.Chunk{cap: nch}
	// one cursor table per side for every chunk's gathers (cx-core-code#164)
	ca := la.indexed_cursor(cx.chunk_rows_max)
	cb := lb.indexed_cursor(cx.chunk_rows_max)
	if nch > 0 && outs.len > 1 && !fj_gather_fields_env_off && !g_fj_gather_fields_off
		&& nch < fused_workers(nch * outs.len) {
		return fj_gather_fields(la, lb, ca, cb, outs, m, absent, nch)
	}
	if nw <= 1 {
		part := fj_gather_chunks(la, lb, ca, cb, outs, m, absent, 0, nch)
		if !part.ok {
			return none
		}
		chunks << part.chunks
	} else {
		mut parts := []FjGathered{len: nw}
		gpp := unsafe { &FjGathered(parts.data) }
		fw_run(nw, fn [la, lb, ca, cb, outs, m, absent, nch, nw, gpp] (w int) {
			unsafe {
				gpp[w] = fj_gather_chunks(la, lb, ca, cb, outs, m, absent, nch * w / nw, nch * (w + 1) / nw)
			}
		})
		for part in parts {
			if !part.ok {
				return none
			}
			chunks << part.chunks
		}
	}
	return cx.list_of_chunks(chunks)
}

// fj_gather_fields gathers the answer's nch chunks a (chunk, field) a worker — the gathers
// fj_gather_chunks makes, the same cells in the same chunks — and makes each chunk of its fields.
fn fj_gather_fields(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, ca cx.ListCursor, cb cx.ListCursor, outs []FjOut, m FjMatches, absent bool, nch int) ?&cx.ShapedRecordList {
	nf := outs.len
	nt := nch * nf
	nw := fused_workers(nt)
	mut cols := []voidptr{len: nt, init: unsafe { nil }}
	mut oks := []bool{len: nt}
	pc := unsafe { &voidptr(cols.data) }
	po := unsafe { &bool(oks.data) }
	fw_run(nw, fn [la, lb, ca, cb, outs, m, absent, nf, nt, nw, pc, po] (w int) {
		for t := w; t < nt; t += nw {
			k := t / nf
			out := outs[t % nf]
			lo := k * cx.chunk_rows_max
			hi := if lo + cx.chunk_rows_max < m.n { lo + cx.chunk_rows_max } else { m.n }
			if out.side == 0 {
				c := la.gather_field_by(out.field, m.slice(0, lo, hi), ca) or { continue }
				unsafe {
					pc[t] = voidptr(c)
				}
			} else if absent {
				unsafe {
					pc[t] = voidptr(cx.column_absent(hi - lo))
				}
			} else {
				c := lb.gather_field_by(out.field, m.slice(1, lo, hi), cb) or { continue }
				unsafe {
					pc[t] = voidptr(c)
				}
			}
			unsafe {
				po[t] = true
			}
		}
	})
	names := outs.map(it.name)
	mut chunks := []&cx.Chunk{cap: nch}
	for k in 0 .. nch {
		lo := k * cx.chunk_rows_max
		hi := if lo + cx.chunk_rows_max < m.n { lo + cx.chunk_rows_max } else { m.n }
		mut kc := []&cx.Column{cap: nf}
		for f in 0 .. nf {
			if !oks[k * nf + f] {
				return none
			}
			kc << unsafe { &cx.Column(cols[k * nf + f]) }
		}
		chunks << cx.chunk_over(names, kc, hi - lo) or { return none }
	}
	g_fj_gather_fields++
	return cx.list_of_chunks(chunks)
}

// FjGathered is one worker's run of the answer's chunks; ok is false when a field did not gather.
struct FjGathered {
	ok     bool
	chunks []&cx.Chunk
}

// fj_gather_chunks gathers the answer's chunks c_lo .. c_hi; with `absent` every right field is
// absent in them. ca and cb are cursors over la and lb, shared by every gather.
fn fj_gather_chunks(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, ca cx.ListCursor, cb cx.ListCursor, outs []FjOut, m FjMatches, absent bool, c_lo int, c_hi int) FjGathered {
	names := outs.map(it.name)
	mut chunks := []&cx.Chunk{cap: c_hi - c_lo}
	for k in c_lo .. c_hi {
		lo := k * cx.chunk_rows_max
		hi := if lo + cx.chunk_rows_max < m.n { lo + cx.chunk_rows_max } else { m.n }
		ra := m.slice(0, lo, hi)
		rb := if absent { ra } else { m.slice(1, lo, hi) }
		mut cols := []&cx.Column{cap: outs.len}
		for out in outs {
			c := if out.side == 0 {
				la.gather_field_by(out.field, ra, ca) or { return FjGathered{} }
			} else if absent {
				cx.column_absent(hi - lo)
			} else {
				lb.gather_field_by(out.field, rb, cb) or { return FjGathered{} }
			}
			cols << c
		}
		chunks << cx.chunk_over(names, cols, hi - lo) or { return FjGathered{} }
	}
	return FjGathered{
		ok:     true
		chunks: chunks
	}
}
