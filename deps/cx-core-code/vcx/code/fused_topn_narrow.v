@[has_globals]
module code

import cx
import math

// fused_topn_narrow.v — cx-platform-store#93 (core gap A of DESIGN-93): a comprehension over a
// shaped record list with [join]s, an [order-by] of the generator's own fields and a [take N]
//
//   [?for [in $o $orders] [join $customers on [= $c.id $o.customer_id] as=c] [where [= $o.paid true]]
//         [order-by $o.total desc $o.id] [take 10] [yield …]]
//
// answers N rows of a million. The walker joins, filters and frames every row before it cuts to
// the N. This pass finds the rows that can reach the N first, over the key columns alone, and
// then the WALKER answers the same comprehension over those few rows:
//
//   1. the best M rows of the generator's list by the [order-by] keys (ties by the row's place,
//      as the stable sort breaks them): one read of the key columns, a bounded heap;
//   2. each joined list narrowed to the rows whose key one of those M rows names;
//   3. the comprehension's clauses before the [order-by] run on the walker over the narrowed
//      sources with a constant yield: how many of the M rows' frames the joins and the [where]s
//      keep. Fewer than the [drop] + [take] ask for: M grows eightfold and 1-3 run again (a
//      [where] that keeps one row in a thousand); when M would pass half the list the pass
//      declines and the walker runs the comprehension whole;
//   4. the comprehension as written runs on the walker over the narrowed sources — its joins,
//      [where]s, order, [drop], [take] and yield are the walker's own.
//
// Why the answer is the walker's: the rows are ordered by (keys, place), a total order the
// clauses before the [order-by] cannot change (they keep or drop a row's frames, in the row's
// place). When the best M rows hold at least D + N kept frames, every frame of a row outside the
// M sorts after all of them, so the first D + N frames of the whole list are frames of the M;
// a joined list's rows no kept row names take part in no frame. The narrowed sources keep their
// rows in the lists' order, so ties and a duplicate join key answer in the walker's order.
//
// With no [join] (cx-platform-store#107: the store's single-table ORDER BY … LIMIT … OFFSET,
// [in $o $list] ([where …])* [order-by KEYS] ([drop D])? [take N]) each kept row is exactly one
// frame, so no counting is needed: with no [where] the best D + N rows of the list are the
// walker's first D + N frames; with [where]s the columns answer (sf_where_preds, fused_select.v's
// plan) the rows they keep are read first (fs_kept_rows) and the heap takes the best D + N of
// those. One heap, D + N up to the rows there are — no growth loop and no decline past half the
// list (a deep [drop] stays at 16 bytes a row). A [where] of another shape keeps the loop below.
//
// What it must prove, or decline (the walker then runs the comprehension whole — named by
// CX_STRICT_FALLBACK as every fallback is):
//   - the clauses the narrowing skips for the rows outside the M cannot refuse or do anything:
//     a join's condition is one equality between a field of the joined list and a field of the
//     generator's list, both columns of ints or both of text with every cell present; a [where]
//     is a comparison of such a field with a literal of its kind (or an [and] of them). The
//     yield is unrestricted: the walker evaluates it for the rows it answers, once;
//   - every [order-by] key is a field of the generator's list whose column is ints, floats or
//     text (utf8 or dict), one kind in every chunk, no NaN: the order the heap keeps is the order
//     the walker sorts. Keys that are all ints / floats with every cell present rank on the i64
//     heap (tn_best_of); a text key, or a key with a null cell (cx-platform-store#107 P2), takes
//     the heap of row places (tn_best_places), which compares two rows through the columns as
//     keyed_lt does — a null key last in both directions, text by V's string `<`. A key column
//     with an ABSENT cell declines: the walker refuses that row's `$o.F` ('no member') — unless
//     the key is read absent-tolerant, [$map-get $o "F"] (cx-core-code#334: the store's read of a
//     column some row lacks), whose absence sorts as a null does (order_key_is_null).

__global g_fused_topn_runs = 0 // comprehensions answered from narrowed sources

const tn_first_m = 64
const tn_grow = 8

// TnJoin — one [join]: the joined list, its key column, the generator's key column
struct TnJoin {
	clause int // the join's generator clause
	lb     &cx.ShapedRecordList = unsafe { nil }
	bf     int // the joined list's key field
	pf     int // the generator's key field
	text   bool
}

// tn_class is the kind every cell of field `fi` holds — `i` int, `f` float, `b` bool, `t` text —
// when every chunk's column is that kind with no null or absent cell; 0 otherwise.
fn tn_class(l &cx.ShapedRecordList, fi int) u8 {
	mut cl := u8(0)
	for ch in l.chunks {
		if fi >= ch.col_count() {
			return 0
		}
		c := ch.col(fi)
		if !c.all_valid() {
			return 0
		}
		k := match c.kind() {
			.integer { if c.scalar_type() == .int_type { u8(`i`) } else { u8(0) } }
			.float64 { if c.scalar_type() == .float_type { u8(`f`) } else { u8(0) } }
			.boolean { if c.scalar_type() == .bool_type { u8(`b`) } else { u8(0) } }
			.utf8, .dict { if c.scalar_type() == .string_type { u8(`t`) } else { u8(0) } }
			else { u8(0) }
		}
		if k == 0 || (cl != 0 && k != cl) {
			return 0
		}
		cl = k
	}
	return cl
}

// tn_lit_class is the kind of a plain literal, 0 for anything else
fn tn_lit_class(n cx.ProgramNode) u8 {
	if n !is cx.ProgramLiteral {
		return 0
	}
	l := n as cx.ProgramLiteral
	if l.data_type() != '' || l.items().len > 0 || l.attrs().len > 0 || l.slots().len > 0 {
		return 0
	}
	return match l.kind {
		.int_lit { u8(`i`) }
		.float_lit { u8(`f`) }
		.bool_lit { u8(`b`) }
		.string_lit { if l.str_val().contains('{') || l.bare_run() || l.prose_body() { u8(0) } else { u8(`t`) } }
		else { u8(0) }
	}
}

// tn_field_class is the kind of `$v.F` for a bound list's variable v, 0 when it is no such read
fn tn_field_class(n cx.ProgramNode, binds []string, keys [][]string, lists []&cx.ShapedRecordList) u8 {
	if n !is cx.ProgramBinding {
		return 0
	}
	b := n as cx.ProgramBinding
	bi := binds.index(b.name)
	if bi < 0 {
		return 0
	}
	fi := fl_field_of(n, b.name, keys[bi])
	if fi < 0 {
		return 0
	}
	return tn_class(lists[bi], fi)
}

// tn_safe_cond: a [where] the walker answers true or false on every row, whatever the row — a
// comparison of a field with a literal of its kind, or an [and] of such
fn tn_safe_cond(n cx.ProgramNode, binds []string, keys [][]string, lists []&cx.ShapedRecordList, env &MatchEnv) bool {
	if n !is cx.ProgramLiteral {
		return false
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.attrs().len > 0 || l.slots().len > 0 || fused_name_rebound(l.name(), env) {
		return false
	}
	if l.name() == 'and' {
		if l.items().len < 2 {
			return false
		}
		for it in l.items() {
			if !tn_safe_cond(it, binds, keys, lists, env) {
				return false
			}
		}
		return true
	}
	if l.name() !in ['=', '!=', '<', '<=', '>', '>='] || l.items().len != 2 {
		return false
	}
	mut fc := tn_field_class(l.items()[0], binds, keys, lists)
	mut lc := tn_lit_class(l.items()[1])
	if fc == 0 {
		fc = tn_field_class(l.items()[1], binds, keys, lists)
		lc = tn_lit_class(l.items()[0])
	}
	if fc == 0 || fc != lc {
		return false
	}
	return l.name() in ['=', '!='] || fc == `i` || fc == `f`
}

// tn_list_of: the shaped record list a clause's source names by a bare binding
fn tn_list_of(c cx.ProgramForClause, env &MatchEnv) ?&cx.ShapedRecordList {
	src := c.source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' || sb.is_rest() {
		return none
	}
	v := env.bind_get(sb.name) or { return none }
	l := v.shaped_record_list()?
	if l.flags != 0 || l.chunks.len == 0 {
		return none
	}
	return l
}

// tn_sf_names_free: no operator a column-answered [where] reads (sf_where_preds) is rebound
fn tn_sf_names_free(env &MatchEnv) bool {
	for ops in [sf_select_ops, sf_tree_names] {
		for op in ops {
			if fused_name_rebound(op, env) {
				return false
			}
		}
	}
	return true
}

// tn_rank is a float's place as an i64 that orders as the float does (no NaN reaches it; the two
// zeros rank the same)
@[inline]
fn tn_rank(v f64) i64 {
	if v == 0.0 {
		return 0
	}
	b := i64(math.f64_bits(v))
	return if b < 0 { b ^ i64(0x7fffffffffffffff) } else { b }
}

// tn_best_of answers the best m rows of l by the keys (fields, descs, floats), ties by the row's
// place — in the list's order — or none when a float key holds a NaN; over the rows `only` names
// (list-wide, ascending) when `use_only` is set — the rows a join-less comprehension's [where]s
// keep (cx-platform-store#107) — else over every row.
fn tn_best_of(l &cx.ShapedRecordList, fields []int, descs []bool, floats []bool, m int, only []int, use_only bool) ?[]int {
	if m <= 0 {
		return []int{}
	}
	nk := fields.len
	mut hk := []i64{len: m * nk} // the heap's keys, nk a row: the WORST kept row at the root
	mut hr := []int{len: m}
	mut hn := 0
	mut cur := []i64{len: nk}
	any_float := floats.any(it) // every float cell is read: a NaN anywhere declines
	mut base := 0
	mut oi := 0 // the next of `only`
	for ch in l.chunks {
		mut cols := []&cx.Column{cap: nk}
		for f in fields {
			cols << ch.col(f)
		}
		rows := cols[0].len()
		mut next := 0
		for {
			mut r := 0
			if use_only {
				if oi >= only.len || only[oi] >= base + rows {
					break
				}
				r = only[oi] - base
				oi++
			} else {
				if next >= rows {
					break
				}
				r = next
				next++
			}
			// the row's keys as ranks that order ascending: a desc key's rank is inverted
			mut worse := false
			mut decided := false
			for k in 0 .. nk {
				mut v := i64(0)
				if floats[k] {
					fv := cols[k].float_value(r)
					if fv != fv {
						return none
					}
					v = tn_rank(fv)
				} else {
					v = cols[k].int_value(r)
				}
				if descs[k] {
					v = ~v
				}
				cur[k] = v
				if hn == m && !decided {
					// against the root: a later row with the root's keys is worse (its place)
					if v > hk[k] {
						worse = true
						decided = true
					} else if v < hk[k] {
						decided = true
					}
				}
				if worse && !any_float {
					break
				}
			}
			if hn == m {
				if worse || !decided {
					continue
				}
				// replace the root and sift down
				for k in 0 .. nk {
					hk[k] = cur[k]
				}
				hr[0] = base + r
				mut at := 0
				for {
					mut big := at
					if 2 * at + 1 < hn && tn_after(hk, hr, 2 * at + 1, big, nk) {
						big = 2 * at + 1
					}
					if 2 * at + 2 < hn && tn_after(hk, hr, 2 * at + 2, big, nk) {
						big = 2 * at + 2
					}
					if big == at {
						break
					}
					tn_swap(mut hk, mut hr, at, big, nk)
					at = big
				}
				continue
			}
			// fill: push and sift up
			for k in 0 .. nk {
				hk[hn * nk + k] = cur[k]
			}
			hr[hn] = base + r
			mut up := hn
			hn++
			for up > 0 {
				p := (up - 1) / 2
				if !tn_after(hk, hr, up, p, nk) {
					break
				}
				tn_swap(mut hk, mut hr, up, p, nk)
				up = p
			}
		}
		base += rows
	}
	mut out := hr[..hn].clone()
	out.sort()
	return out
}

// tn_after: heap slot a sorts after slot b (its keys, then its place)
@[inline]
fn tn_after(hk []i64, hr []int, a int, b int, nk int) bool {
	for k in 0 .. nk {
		x, y := hk[a * nk + k], hk[b * nk + k]
		if x != y {
			return x > y
		}
	}
	return hr[a] > hr[b]
}

@[inline]
fn tn_swap(mut hk []i64, mut hr []int, a int, b int, nk int) {
	for k in 0 .. nk {
		hk[a * nk + k], hk[b * nk + k] = hk[b * nk + k], hk[a * nk + k]
	}
	hr[a], hr[b] = hr[b], hr[a]
}

// TnKeys — the [order-by] keys over the generator's list: each key's field, direction and kind
// (tn_key_class), and whether the heap of row places must rank them
struct TnKeys {
	fields   []int
	descs    []bool
	floats   []bool
	classes  []u8
	by_place bool
}

// tn_pick answers the best m rows by the keys (over `only` when `use_only`), in the list's order:
// the i64 heap for all-valid int / float keys (P1's and cx-platform-store#93's path, unchanged),
// the heap of row places otherwise
fn tn_pick(l &cx.ShapedRecordList, ks TnKeys, m int, only []int, use_only bool) ?[]int {
	if ks.by_place {
		return tn_best_places(l, ks, m, only, use_only)
	}
	return tn_best_of(l, ks.fields, ks.descs, ks.floats, m, only, use_only)
}

// tn_key_class is an [order-by] key column's kind as the heap of row places reads it — `i` int,
// `f` float, `t` text (utf8 or dict, scalar type string) — one kind in every chunk that holds a
// value, and whether any cell is null (cx-platform-store#107 P2). A chunk whose column holds no
// value at all (null_col) takes any kind; `n` when no chunk holds a value. 0 for any other kind,
// two kinds, or an ABSENT cell anywhere — the walker's `$o.F` refuses a record without the key
// (CXER0001 'no member'), so the pass declines and the walker answers that.
//
// `tol` (cx-core-code#334): the key is read absent-tolerant, [$map-get $o "F"] — an absent cell is
// the absence that key reads, which keyed_lt sorts as a null (order_key_is_null): last in both
// directions, tied with a null; such a column ranks on the heap of row places like a null one.
fn tn_key_class(l &cx.ShapedRecordList, fi int, tol bool) (u8, bool) {
	mut cl := u8(0)
	mut missing := false
	for ch in l.chunks {
		if fi >= ch.col_count() {
			return 0, false
		}
		c := ch.col(fi)
		if c.absent_count() > 0 {
			if !tol {
				return 0, false
			}
			missing = true
		}
		if !c.all_valid() {
			missing = true
		}
		if c.kind() == .null_col {
			missing = true
			continue
		}
		k := match c.kind() {
			.integer { if c.scalar_type() == .int_type { u8(`i`) } else { u8(0) } }
			.float64 { if c.scalar_type() == .float_type { u8(`f`) } else { u8(0) } }
			.utf8, .dict { if c.scalar_type() == .string_type { u8(`t`) } else { u8(0) } }
			else { u8(0) }
		}
		if k == 0 || (cl != 0 && k != cl) {
			return 0, false
		}
		cl = k
	}
	if cl == 0 {
		return u8(`n`), true
	}
	return cl, missing
}

// TnPlaceCols — the key columns of every chunk, nk a chunk, as the heap of row places reads them
struct TnPlaceCols {
	nk      int
	cols    []&cx.Column // chunk * nk + key
	dicts   []&cx.Column // a dict column's dictionary, else the column itself
	isdict  []bool
	allv    []bool // no null cell: the validity bitmap is not read
	classes []u8
	descs   []bool
}

// tn_place_missing: row r of column slot j is null or absent (order_key_is_null; an absent cell
// only in a key read absent-tolerant, tn_key_class)
@[inline]
fn tn_place_missing(pc &TnPlaceCols, j int, r int) bool {
	if pc.allv[j] {
		return false
	}
	return !pc.cols[j].present_at(r) || !pc.cols[j].valid_at(r)
}

// tn_place_text is row r's text in column slot j: a view of the column's bytes, no copy
@[inline]
fn tn_place_text(pc &TnPlaceCols, j int, r int) string {
	if pc.isdict[j] {
		return pc.dicts[j].text_at(pc.cols[j].dict_index(r))
	}
	return pc.cols[j].text_at(r)
}

// tn_place_cmp orders two rows, each packed as chunk << 32 | row, as the walker's stable sort does
// (keyed_lt, then the place): a null key after every other one in both directions, two null
// keys tied on it; ints and floats by value (the two zeros tie), text by V's string `<`
// (node_compare's string arm); `desc` inverts the value only. Negative: a sorts first.
fn tn_place_cmp(pc &TnPlaceCols, a i64, b i64) int {
	ach := int(a >> 32)
	ar := int(a & 0xffffffff)
	bch := int(b >> 32)
	br := int(b & 0xffffffff)
	for k in 0 .. pc.nk {
		ja := ach * pc.nk + k
		jb := bch * pc.nk + k
		am := tn_place_missing(pc, ja, ar)
		bm := tn_place_missing(pc, jb, br)
		if am || bm {
			if am && bm {
				continue
			}
			return if am { 1 } else { -1 }
		}
		mut r := 0
		cl := pc.classes[k]
		if cl == `i` {
			x := pc.cols[ja].int_value(ar)
			y := pc.cols[jb].int_value(br)
			r = if x < y { -1 } else if x > y { 1 } else { 0 }
		} else if cl == `f` {
			x := pc.cols[ja].float_value(ar)
			y := pc.cols[jb].float_value(br)
			r = if x < y { -1 } else if x > y { 1 } else { 0 }
		} else if cl == `t` {
			x := tn_place_text(pc, ja, ar)
			y := tn_place_text(pc, jb, br)
			r = if x < y { -1 } else if x > y { 1 } else { 0 }
		}
		if r != 0 {
			return if pc.descs[k] { -r } else { r }
		}
	}
	return if a < b { -1 } else if a > b { 1 } else { 0 }
}

// tn_best_places is tn_best_of for keys the i64 heap cannot rank (cx-platform-store#107 P2): a
// text key, or a key with a null cell. The heap holds row places only (8 bytes a kept
// row, no key copy) and compares two rows through the columns (tn_place_cmp). The walker re-sorts
// the rows it is given, so the heap need only keep the same SET as the walker's first m frames.
// None when a present float key cell is a NaN.
fn tn_best_places(l &cx.ShapedRecordList, ks TnKeys, m int, only []int, use_only bool) ?[]int {
	if m <= 0 {
		return []int{}
	}
	nk := ks.fields.len
	mut cols := []&cx.Column{cap: l.chunks.len * nk}
	mut dicts := []&cx.Column{cap: l.chunks.len * nk}
	mut isdict := []bool{cap: l.chunks.len * nk}
	mut allv := []bool{cap: l.chunks.len * nk}
	mut bases := []int{cap: l.chunks.len}
	mut lens := []int{cap: l.chunks.len}
	mut base := 0
	for ch in l.chunks {
		bases << base
		for f in ks.fields {
			c := ch.col(f)
			cols << c
			if c.kind() == .dict {
				d := c.dictionary() or { return none }
				dicts << d
				isdict << true
			} else {
				dicts << c
				isdict << false
			}
			allv << (c.all_valid() && c.kind() != .null_col)
		}
		rows := ch.col(ks.fields[0]).len()
		lens << rows
		base += rows
	}
	pc := &TnPlaceCols{
		nk:      nk
		cols:    cols
		dicts:   dicts
		isdict:  isdict
		allv:    allv
		classes: ks.classes
		descs:   ks.descs
	}
	any_float := ks.floats.any(it)
	mut hp := []i64{len: m} // the kept rows' places: the WORST kept row at the root
	mut hn := 0
	mut oi := 0 // the next of `only`
	for chi in 0 .. l.chunks.len {
		rows := lens[chi]
		cb := bases[chi]
		mut next := 0
		for {
			mut r := 0
			if use_only {
				if oi >= only.len || only[oi] >= cb + rows {
					break
				}
				r = only[oi] - cb
				oi++
			} else {
				if next >= rows {
					break
				}
				r = next
				next++
			}
			if any_float {
				for k in 0 .. nk {
					j := chi * nk + k
					if ks.floats[k] && !tn_place_missing(pc, j, r) {
						fv := cols[j].float_value(r)
						if fv != fv {
							return none
						}
					}
				}
			}
			cur := (i64(chi) << 32) | i64(r)
			if hn == m {
				// a later row tied with the root is worse (its place): replace on strictly better
				if tn_place_cmp(pc, cur, hp[0]) >= 0 {
					continue
				}
				hp[0] = cur
				mut at := 0
				for {
					mut big := at
					if 2 * at + 1 < hn && tn_place_cmp(pc, hp[2 * at + 1], hp[big]) > 0 {
						big = 2 * at + 1
					}
					if 2 * at + 2 < hn && tn_place_cmp(pc, hp[2 * at + 2], hp[big]) > 0 {
						big = 2 * at + 2
					}
					if big == at {
						break
					}
					hp[at], hp[big] = hp[big], hp[at]
					at = big
				}
				continue
			}
			// fill: push and sift up
			hp[hn] = cur
			mut up := hn
			hn++
			for up > 0 {
				p := (up - 1) / 2
				if tn_place_cmp(pc, hp[up], hp[p]) <= 0 {
					break
				}
				hp[up], hp[p] = hp[p], hp[up]
				up = p
			}
		}
	}
	mut out := []int{len: hn}
	for x in 0 .. hn {
		out[x] = bases[int(hp[x] >> 32)] + int(hp[x] & 0xffffffff)
	}
	out.sort()
	return out
}

// tn_seq is the rows of l as a sequence of its records, in the given (ascending) order
fn tn_seq(l &cx.ShapedRecordList, rows []int) cx.Node {
	mut items := []cx.Node{cap: rows.len}
	for r in rows {
		items << l.record(r)
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}

// tn_join_rows: the rows of the joined list whose key one of the generator's kept rows names
fn tn_join_rows(l &cx.ShapedRecordList, rows []int, j TnJoin) []int {
	mut ints := map[i64]bool{}
	mut texts := map[string]bool{}
	for r in rows {
		pch, pi := l.chunk_of(r)
		pc := pch.col(j.pf)
		if j.text {
			texts[fj_text(pc, pi)] = true
		} else {
			ints[pc.int_value(pi)] = true
		}
	}
	mut out := []int{}
	mut base := 0
	for ch in j.lb.chunks {
		c := ch.col(j.bf)
		n := c.len()
		for i in 0 .. n {
			if j.text {
				if fj_text(c, i) in texts {
					out << base + i
				}
			} else if c.int_value(i) in ints {
				out << base + i
			}
		}
		base += n
	}
	return out
}

// eval_for_comp_fused_topn answers (the comprehension's value, true) from narrowed sources, or
// (_, false): the walker runs it whole.
fn eval_for_comp_fused_topn(f cx.ProgramForComp, mut env MatchEnv) !(cx.Node, bool) {
	no := cx.Node{}
	if fused_off || g_fused_force_off || f.clauses.len < 3 || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return no, false
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.join || c0.bind == '' || c0.bind == '_' {
		return no, false
	}
	if _ := c0.pattern {
		return no, false
	}
	if _ := c0.expr {
		return no, false
	}
	l := tn_list_of(c0, env) or { return no, false }
	n := l.len()
	if n < fused_floor() {
		return no, false
	}
	mut binds := [c0.bind]
	mut keys := [fj_keys(l) or { return no, false }]
	mut lists := [l]
	mut joins := []TnJoin{}
	mut conds := []cx.ProgramNode{}
	mut i := 1
	for i < f.clauses.len {
		c := f.clauses[i]
		if _ := c.pattern {
			return no, false
		}
		if c.join {
			if c.kind != .generator || c.join_left || c.bind == '' || c.bind == '_'
				|| c.bind in binds || i + 1 >= f.clauses.len || fused_name_rebound('=', env) {
				return no, false
			}
			if _ := c.expr {
				return no, false
			}
			on := f.clauses[i + 1]
			if !on.join_on || on.kind != .filter {
				return no, false
			}
			if _ := on.pattern {
				return no, false
			}
			cond := on.expr or { return no, false }
			lb := tn_list_of(c, env) or { return no, false }
			kb := fj_keys(lb) or { return no, false }
			bside, pside := join_eq_sides(cond, c.bind) or { return no, false }
			bf := fl_field_of(bside, c.bind, kb)
			pf := fl_field_of(pside, c0.bind, keys[0])
			if bf < 0 || pf < 0 {
				return no, false
			}
			cb := tn_class(lb, bf)
			if cb != tn_class(l, pf) || (cb != `i` && cb != `t`) {
				return no, false
			}
			joins << TnJoin{
				clause: i
				lb:     lb
				bf:     bf
				pf:     pf
				text:   cb == `t`
			}
			binds << c.bind
			keys << kb
			lists << lb
			i += 2
			continue
		}
		if c.kind == .filter && !c.join_on && !c.having {
			conds << (c.expr or { return no, false })
			i++
			continue
		}
		break
	}
	// … [order-by KEYS] ([drop D])? [take N], and nothing after
	if i >= f.clauses.len || f.clauses[i].kind != .order_by {
		return no, false
	}
	head := i // the clauses before the [order-by]
	// cx-platform-store#107: with no join, [where]s the columns answer (fused_select.v's plan)
	// keep their rows first — every row's [where] decided as the walker decides it, none refused
	mut kept_rows := []int{}
	mut by_cols := false
	if joins.len == 0 && conds.len > 0 && tn_sf_names_free(env) {
		if preds := sf_where_preds_x(f.clauses[1..head], c0.bind, keys[0], l, sf_select_ops, &env, true) {
			p := SfPlan{
				preds: preds
				ya:    -1
				yb:    -1
			}
			by_cols = true
			kept_rows = fs_kept_rows(l, &p) or {
				by_cols = false
				[]int{}
			}
		}
	}
	// a [where] reads the lists' variables wherever it stands: checked with every join known
	if !by_cols {
		for cond in conds {
			if !tn_safe_cond(cond, binds, keys, lists, env) {
				return no, false
			}
		}
	}
	oc := f.clauses[i]
	if oc.order_keys.len == 0 {
		return no, false
	}
	mut fields := []int{}
	mut descs := []bool{}
	mut floats := []bool{}
	mut classes := []u8{}
	mut by_place := false // a text key or a null cell: the heap of row places
	for k in oc.order_keys {
		if k.direction !in ['', 'asc', 'desc'] {
			return no, false
		}
		mut fi := fl_field_of(k.expr, c0.bind, keys[0])
		mut tol := false
		if fi < 0 {
			// cx-core-code#334: [$map-get $o "F"], the store's read of a column some row lacks
			fi = fl_tolerant_field_of(k.expr, c0.bind, keys[0], &env)
			tol = true
		}
		if fi < 0 {
			return no, false
		}
		kc, missing := tn_key_class(l, fi, tol)
		if kc == 0 {
			return no, false
		}
		if missing || kc == `t` || kc == `n` {
			by_place = true
		}
		fields << fi
		descs << (k.direction == 'desc')
		floats << (kc == `f`)
		classes << kc
	}
	keyspec := TnKeys{
		fields:   fields
		descs:    descs
		floats:   floats
		classes:  classes
		by_place: by_place
	}
	i++
	mut want := 0
	if i < f.clauses.len && f.clauses[i].kind == .drop {
		want = fs_limit_of(f.clauses[i]) or { return no, false }
		i++
	}
	if i != f.clauses.len - 1 || f.clauses[i].kind != .take {
		return no, false
	}
	take := fs_limit_of(f.clauses[i]) or { return no, false }
	if take == 0 || want > max_int - take {
		return no, false
	}
	want += take
	// the narrowed sources ride bindings no program can name
	mut names := []string{cap: binds.len}
	mut saves := []BindSave{cap: binds.len}
	for k in 0 .. binds.len {
		nm := ' topn-src-${k}'
		names << nm
		saves << env.bind_save(nm)
	}
	defer {
		for k, nm in names {
			env.bind_restore(nm, saves[k])
		}
	}
	mut clauses := f.clauses.clone()
	clauses[0] = cx.ProgramForClause{
		...clauses[0]
		source: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
			name: names[0]
		}))
	}
	for k, j in joins {
		clauses[j.clause] = cx.ProgramForClause{
			...clauses[j.clause]
			source: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
				name: names[k + 1]
			}))
		}
	}
	counter := cx.ProgramForComp{
		clauses: clauses[..head]
		yield:   cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
			kind:    .int_lit
			int_val: 1
			src:     '1'
		}))
	}
	// cx-platform-store#107: with no join each kept row is exactly one frame, so the best D + N
	// rows (of the kept ones when the columns answered the [where]s; of the list with none) hold
	// the walker's first D + N frames: one heap, no growth, no decline however deep the [drop]
	if joins.len == 0 && (by_cols || conds.len == 0) {
		m := if by_cols { math.min(want, kept_rows.len) } else { math.min(want, n) }
		rows := tn_pick(l, keyspec, m, kept_rows, by_cols) or { return no, false }
		env.bind_set(names[0], tn_seq(l, rows))
		g_fused_runs++
		g_fused_topn_runs++
		return eval_for_comp_pivot(cx.ProgramForComp{
			...f
			clauses: clauses
		}, mut env)!, true
	}
	mut m := if want > tn_first_m / 4 { want * 4 } else { tn_first_m }
	for {
		if m > n / 2 {
			return no, false
		}
		rows := tn_pick(l, keyspec, m, []int{}, false) or { return no, false }
		env.bind_set(names[0], tn_seq(l, rows))
		for k, j in joins {
			env.bind_set(names[k + 1], tn_seq(j.lb, tn_join_rows(l, rows, j)))
		}
		kept := eval_for_comp_pivot(counter, mut env) or { return no, false }
		ks, ok := seq_items(kept)
		if !ok {
			return no, false
		}
		if ks.len >= want {
			break
		}
		if m > max_int / tn_grow {
			return no, false
		}
		m *= tn_grow
	}
	g_fused_runs++
	g_fused_topn_runs++
	return eval_for_comp_pivot(cx.ProgramForComp{
		...f
		clauses: clauses
	}, mut env)!, true
}
