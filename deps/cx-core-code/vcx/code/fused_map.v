@[has_globals]
module code

import cx
import hash
import os
import sync

// fused_map.v — a lookup map built on the columns (cx-core-code#163 lever 5: TPC-H q3, q9, q10,
// q12, q21 …; cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [?for-map [in $o $orders] [where [< $o.o_orderdate "1995-03-15"]] [yield-map $o.o_orderkey $o]]
//
// answers what the walker answers — for each record of the list every [where] keeps, in order, an
// entry keyed by the key field's value — built straight from the columns: the [where]s are a
// selection's (sf_where_preds, the kept rows found on the workers by fs_kept_rows), the key is an
// int or text field with no null or absent cell (fj_key_kind), and the value is `true`, a field
// with no null or absent cell, or the record itself (the chunk's own record, as the walker binds
// it). No frame, no pair carrier and no duplicate-key map is made per row; the entries go through
// cx.mk_map as the walker's do, so the map and its lookup index are the walker's.
//
// A key the kept rows hold twice is the walker's to refuse (CXERMAP-DUPKEY): the pass finds it
// before it builds anything and answers false. Anything else — another clause, a key or a value
// that is an expression, a key of another kind, a column with a null or absent cell — answers false
// before anything is evaluated, and the walker runs the comprehension.

// the value an entry carries: `true`, a field's cell, or the record
const fm_value_true = 0
const fm_value_field = 1
const fm_value_record = 2
// fm_value_kernel: a lookup (lever 8, fused_lookup.v) or a text slice (lever 10, fused_slice.v),
// read a chunk at a time
const fm_value_kernel = 3

// g_fm_lazy_maps counts the maps the pass answered as lazy maps (cx-core-data map_lazy.v;
// fused_lazy_map_test.v)
__global g_fm_lazy_maps = u64(0)

// g_fm_rec_tables counts the field tables fm_rec_table made from a record map's columns, and
// g_fm_rec_keys the key slots it placed for such a map — once, shared by every field's table
// (cx-core-code#163, TPC-H q16; fused_rec_field_test.v)
__global g_fm_rec_tables = u64(0)
__global g_fm_rec_keys = u64(0)

// g_fm_text_cells counts the cells fm_lookup_of read from a utf8 (no dictionary) value column to
// make its text table (cx-core-code#163, TPC-H q18's $names: fused_map_text_test.v)
__global g_fm_text_cells = u64(0)

fn eval_for_comp_fused_map(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	// cx-core-code#309 piece P19 stmt-scratch-tmp: the [?for-map] a [?let] binds that the rule
	// admits (fused_stmt_scratch.v) — its presence table and kept rows are the statement's arena's
	// (fused_stmt_tmp.v); a nested pass answers for itself
	prev := g_st_fm
	g_st_fm = st_for_map_on(f)
	v, ok := eval_for_comp_fused_map_x(f, mut env, mut pr) or {
		g_st_fm = prev
		return err
	}
	g_st_fm = prev
	return v, ok
}

// eval_for_comp_fused_map_x is eval_for_comp_fused_map's pass, the arena's hint aside.
fn eval_for_comp_fused_map_x(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	if fused_off || g_fused_force_off || f.path.len > 0 || f.outer_form != .map
		|| f.yield_form != .map || f.clauses.len < 1 || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return cx.mk_null(), false
	}
	vexpr := f.yield_value or { return cx.mk_null(), false }
	c0 := f.clauses[0]
	l := fj_list_of(c0, mut env) or { return cx.mk_null(), false }
	if l.flags != 0 || l.len() < fused_floor() {
		return cx.mk_null(), false
	}
	keys := fj_keys(l) or { return cx.mk_null(), false }
	// the key: one int or text field, or (lever 16) a tuple of two or more int fields — the walker's
	// compound key (CKEY-1: a sequence of ints, keyed by its canonical image)
	mut kf := fl_field_of(f.yield, c0.bind, keys)
	mut kk := 0
	mut tkf := []int{}
	if kf < 0 {
		tkf = fm_tuple_key_of(f.yield, c0.bind, keys, l) or { return cx.mk_null(), false }
		kf = tkf[0]
		kk = 1
	} else {
		kk = fj_key_kind(l, kf)
	}
	if kk == 0 {
		return cx.mk_null(), false
	}
	mut vk, vf := fm_value_of(vexpr, c0.bind, keys, l)
	mut lx := FlExpr{}
	if vk < 0 {
		// a value that is a lookup (cx-core-code#163 lever 8): [$map:get $M K] of a map of int or
		// text values by an int field or another such lookup; or a text slice (lever 10)
		if x := fl_lookup_of(vexpr, c0.bind, keys, l, []string{}, []FlExpr{}, &env) {
			lx = x
		} else {
			lx = fl_slice_of(vexpr, c0.bind, keys, l, &env) or { return cx.mk_null(), false }
		}
		vk = fm_value_kernel
	}
	for ops in [sf_select_ops, sf_tree_names] {
		for op in ops {
			if fused_name_rebound(op, &env) {
				return cx.mk_null(), false
			}
		}
	}
	mut preds := []SfPred{}
	if f.clauses.len > 1 {
		preds = sf_where_preds(f.clauses[1..], c0.bind, keys, l, sf_select_ops, &env) or {
			return cx.mk_null(), false
		}
	}
	mut rows := []int{}
	all := preds.len == 0
	if !all {
		p := SfPlan{
			preds: preds
			ya:    -1
			yb:    -1
		}
		g_st_rows_tab = g_st_fm
		rows = fs_kept_rows(l, &p) or {
			g_st_rows_tab = false
			return cx.mk_null(), false
		}
		g_st_rows_tab = false
	}
	n := if all { l.len() } else { rows.len }
	// cx-core-code#309 piece 87 (TPC-H q18's $names: 150,000 distinct c_name, 100 read): an int key
	// to a utf8 column's text — each key's row placed (FmRec's slots: a key two kept rows hold is
	// the walker's to refuse) and the map a LAZY map; the walker's [$map:get M K] reads the row's
	// cell (fl_pre_get), a kernel's read has the text table made then (fl_pre_find)
	if tkf.len == 0 && kk == 1 && vk == fm_value_field && n > 0 && !fm_text_rows_env_off
		&& !g_fm_text_rows_off && fm_text_utf8(l, vf) {
		mut z := &FmRec{
			l:    l
			kf:   kf
			keys: keys
			rows: rows
			all:  all
			n:    n
			mu:   sync.new_mutex()
			st:   g_st_fm
		}
		if !fm_rec_rows(mut z) {
			return cx.mk_null(), false // a key twice: the walker's to refuse (CXERMAP-DUPKEY)
		}
		mv := cx.mk_lazy_map(n, 0, FmLazy{
			l:    l
			kf:   kf
			rows: rows
			all:  all
			n:    n
			vk:   vk
			vf:   vf
			lx:   lx
		})
		if cx.map_is_lazy(mv) {
			g_fm_lazy_maps++
		}
		fl_pre_put(mv, &FlLookup{
			nk:   1
			text: true
			trow: z
			tvf:  vf
		})
		g_fm_text_rows++
		fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
		g_fused_runs++
		return mv, true
	}
	// cx-core-code#272: an int key whose value the lookup table holds — the table is made first
	// (its build finds a key twice, the walker's to refuse), and the map is a LAZY map
	// (cx-core-data map_lazy.v) whose entries and index are made from the columns by the first read
	// that needs them: a later kernel's [$map:get] reads the table (TPC-H q12's priorities, q09's
	// years: the distinct check, the entries and the map's index were 149 of q12's 160 ms at SF1)
	if tkf.len == 0 && kk == 1 && (vk == fm_value_field || vk == fm_value_kernel) {
		lk, dup := fm_lookup_of(l, kf, rows, all, n, vk, vf, lx)
		if dup {
			return cx.mk_null(), false
		}
		if !isnil(lk) {
			mv := cx.mk_lazy_map(n, 0, FmLazy{
				l:    l
				kf:   kf
				rows: rows
				all:  all
				n:    n
				vk:   vk
				vf:   vf
				lx:   lx
			})
			if cx.map_is_lazy(mv) {
				g_fm_lazy_maps++
			}
			fl_pre_put(mv, lk)
			fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
			g_fused_runs++
			return mv, true
		}
	}
	// cx-core-code#309 (TPC-H q21's $final): an int key to `true` — the kept rows' keys are a
	// presence table (its build finds a key twice, the walker's to refuse) and the map is a LAZY
	// map: a later kernel's [$present [$map:get M K]] reads the table (sp_probe_of), and no
	// distinct check, entry or index is made until another read needs the entries
	if tkf.len == 0 && kk == 1 && vk == fm_value_true && n > 0 && !fm_pres_off {
		sp, dup := fm_pres_of(l, kf, rows, all, n)
		if dup {
			return cx.mk_null(), false
		}
		flags := cx.entries_flags([
			cx.MapEntry{
				key_type:  .int_type
				key_value: cx.sv_of(i64(0))
				value:     cx.mk_bool(true)
			},
		])
		mv := cx.mk_lazy_map(n, flags, FmLazy{
			l:    l
			kf:   kf
			rows: rows
			all:  all
			n:    n
			vk:   vk
			vf:   vf
			lx:   lx
		})
		fl_pre_put(mv, &FlLookup{
			pres: true
			sp:   sp
		})
		g_fm_pres_maps++
		fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
		g_fused_runs++
		return mv, true
	}
	// cx-core-code#309 (TPC-H q03's $open, q10's $cust): an int key to the row's own record — the
	// kept rows' keys are a presence table (its build finds a key twice, the walker's to refuse),
	// the record source is kept beside it (FmRec: a field's table, a key's row) and the map is a
	// LAZY map: a later kernel's [$present [$map:get M K]], its [$map:get M K].F and a grouping's
	// [= $r [$map:get M $key]] (fa_post_eval) read the columns, and no record, entry or index is
	// made until another read needs the entries. l.flags is 0, so no record carries a propagated
	// bit and the entries' flags are none.
	if tkf.len == 0 && kk == 1 && vk == fm_value_record && n > 0 && !fm_rec_lazy_off {
		sp, dup := fm_pres_of(l, kf, rows, all, n)
		if dup {
			return cx.mk_null(), false
		}
		mv := cx.mk_lazy_map(n, 0, FmLazy{
			l:    l
			kf:   kf
			rows: rows
			all:  all
			n:    n
			vk:   vk
			vf:   vf
			lx:   lx
		})
		fl_pre_put_rec_pres(mv, &FmRec{
			l:    l
			kf:   kf
			keys: keys
			rows: rows
			all:  all
			n:    n
			mu:   sync.new_mutex()
			st:   g_st_fm
		}, &FlLookup{
			pres: true
			sp:   sp
		})
		if cx.map_is_lazy(mv) {
			g_fm_rec_lazy++
		}
		fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
		g_fused_runs++
		return mv, true
	}
	// cx-core-code#309 (TPC-H q09's $cost): a tuple of int fields to a field's or a kernel's int or
	// float value — the kept rows' tuples are the lookup table a later kernel's [$map:get M (A, B)]
	// reads (fm_tuple_lookup_of: its build finds a tuple twice, the walker's to refuse) and the map
	// is a LAZY map: no canonical key image, entry or index is made until another read needs the
	// entries. The entries' flags: a compound key's, no propagated bit (the values are scalars).
	if tkf.len > 0 && (vk == fm_value_field || vk == fm_value_kernel) && n > 0 && !fm_tuple_off
		&& !g_fm_tuple_off {
		lk, dup := fm_tuple_lookup_of(l, tkf, rows, all, n, vk, vf, lx)
		if dup {
			return cx.mk_null(), false
		}
		if !isnil(lk) {
			flags := cx.entries_flags([cx.mk_entry_compound('(0, 0)', cx.mk_int(0))])
			mv := cx.mk_lazy_map(n, flags, FmLazy{
				l:    l
				kf:   kf
				tkf:  tkf
				rows: rows
				all:  all
				n:    n
				vk:   vk
				vf:   vf
				lx:   lx
			})
			fl_pre_put(mv, lk)
			g_fm_tuple_maps++
			fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
			g_fused_runs++
			return mv, true
		}
	}
	if tkf.len > 0 {
		if !fm_tuple_keys_distinct(l, tkf, rows, all) {
			return cx.mk_null(), false
		}
	} else if !fm_keys_distinct(l, kf, kk, rows, all) {
		return cx.mk_null(), false
	}
	entries := fm_entries(l, kf, kk, tkf, rows, all, n, vk, vf, lx) or { return cx.mk_null(), false }
	mv := cx.mk_map(entries)
	if vk == fm_value_record && kk == 1 && tkf.len == 0 {
		// cx-core-code#163 (TPC-H q16's $parts): a later kernel's field lookups of these records
		// read tables made from the columns (fm_rec_table), not from the entries
		fl_pre_put_rec(mv, &FmRec{
			l:    l
			kf:   kf
			keys: keys
			rows: rows
			all:  all
			n:    n
			mu:   sync.new_mutex()
			st:   g_st_fm
		})
	}
	fm_report(mut pr, l, keys, preds, kf, vk, vf, tkf, lx)
	g_fused_runs++
	return mv, true
}

// g_fm_pres_maps counts the maps of an int key to `true` the pass answered as a lazy map with a
// presence table beside it (fm_pres_of; fused_map_pres_test.v). fm_pres_off (CX_FUSED_MAP_PRES=0):
// such a map is made eagerly, as before (cx-core-code#309; a measurement reads both).
__global g_fm_pres_maps = u64(0)

const fm_pres_off = os.getenv('CX_FUSED_MAP_PRES') == '0'

// g_fm_rec_lazy counts the maps of an int key to the row's record the pass answered as a lazy map
// with its presence table and record source beside it, g_fm_lazy_entries the lazy maps whose
// entries a read needed (FmLazy.lazy_entries; fused_map_rec_lazy_test.v). fm_rec_lazy_off
// (CX_FUSED_MAP_REC=0): such a map is made eagerly, as before (cx-core-code#309; a measurement
// reads both).
__global g_fm_rec_lazy = u64(0)
__global g_fm_lazy_entries = u64(0)

const fm_rec_lazy_off = os.getenv('CX_FUSED_MAP_REC') == '0'

// Piece 80 (pres_par): a presence table's keys — the kept rows' int keys, a row at a time through
// the column — are read on the workers (fw_run), a range of the kept rows each with its own least
// and greatest key, when the table holds fm_pres_par_min keys or more; the table is filled on the
// caller's thread as before (a key twice: the walker's refusal). q21's $final read its 729,000
// keys on the caller's thread: fm_pres_of 13 of the caller's samples in ten queries (q21's query
// window, cell box-p-cea34, cx build --native, box-p arm64). CX_FUSED_PRES_PAR=0 /
// g_fm_pres_par_off (a test's): read on the caller, as before; g_fm_pres_par counts.
__global g_fm_pres_par = u64(0)
__global g_fm_pres_par_off = false

const fm_pres_par_env_off = os.getenv('CX_FUSED_PRES_PAR') == '0'
const fm_pres_par_min = 32768

fn fm_pres_par_on(n int) bool {
	return !fm_pres_par_env_off && !g_fm_pres_par_off && n >= fm_pres_par_min
}

// Piece 137 (pres_fill): a table of one state a key value is zeroed and written on the workers
// that read its keys when their ranges of kept rows hold key ranges apart from each other, each
// below the next (keys that ascend with the rows — a list loaded in key order: q21's $final,
// 729,000 order keys, a 6 MB table): each worker owns the cells from its least key to the next
// range's, zeroes them, writes its keys' and reads a key twice there (no two ranges write one
// cell). The keys' array is not zero-filled first (fm_pres_keys writes every cell). Ranges that
// overlap, CX_FUSED_PRES_FILL=0 / g_fm_pres_fill_off (a test's): filled on the caller's thread,
// as before; g_fm_pres_fill counts the tables the workers filled.
__global g_fm_pres_fill = u64(0)
__global g_fm_pres_fill_off = false

const fm_pres_fill_env_off = os.getenv('CX_FUSED_PRES_FILL') == '0'

// fm_pres_fill zeroes cells [a, b) of presence table dp and writes state 1 at the offset from
// `lo` of each of the keys kp[k_lo .. k_hi) — every one of them within [a, b); true for a key two
// of them hold.
@[direct_array_access]
fn fm_pres_fill(dp &u8, kp &i64, k_lo int, k_hi int, lo i64, a int, b int) bool {
	unsafe {
		if b > a {
			vmemset(&dp[a], 0, b - a)
		}
		for k in k_lo .. k_hi {
			off := int(u64(kp[k]) - u64(lo))
			if dp[off] != 0 {
				return true
			}
			dp[off] = 1
		}
	}
	return false
}

// fm_pres_keys writes the keys of kept rows [k_lo, k_hi) (every row's when `all`; the rows in
// order) at kp[k] and answers their least and greatest (0, 0 for none).
fn fm_pres_keys(l &cx.ShapedRecordList, kf int, rows []int, all bool, kp &i64, k_lo int, k_hi int) (i64, i64) {
	mut lo := i64(0)
	mut hi := i64(0)
	if k_lo >= k_hi {
		return lo, hi
	}
	first := if all { k_lo } else { rows[k_lo] }
	mut ci := 0
	for ci + 1 < l.chunks.len && l.starts[ci + 1] <= first {
		ci++
	}
	unsafe {
		for k in k_lo .. k_hi {
			i := if all { k } else { rows[k] }
			for ci + 1 < l.chunks.len && l.starts[ci + 1] <= i {
				ci++
			}
			v := l.chunks[ci].col(kf).int_value(i - l.starts[ci])
			kp[k] = v
			if k == k_lo || v < lo {
				lo = v
			}
			if k == k_lo || v > hi {
				hi = v
			}
		}
	}
	return lo, hi
}

// fm_pres_of answers the presence table of the kept rows' int keys (every row's when `all`; n > 0
// of them) — each key's state 1, as sp_state_of reads an entry whose value is `true` — as the
// probe a [where [$present [$map:get M K]]] reads (SfProbe: a table of one state a key value when
// the keys' range is narrow, sp_dense_span, else a hash); true for a key two kept rows hold
// (the walker's CXERMAP-DUPKEY), the table then unfinished.
fn fm_pres_of(l &cx.ShapedRecordList, kf int, rows []int, all bool, n int) (&SfProbe, bool) {
	fill := !fm_pres_fill_env_off && !g_fm_pres_fill_off
	// piece 137: fm_pres_keys writes every cell of `keys` — no zero-fill first
	// (piece P19 stmt-scratch-tmp: the keys die here — the arena's on a statement's thread)
	mut keys := if fill { st_tmp_un[i64](n) } else { st_tmp[i64](n) }
	mut lo := i64(0)
	mut hi := i64(0)
	kp := unsafe { &i64(keys.data) }
	t := if fm_pres_par_on(n) { fused_workers(n / fm_pres_par_min + 1) } else { 1 }
	mut los := []i64{len: t}
	mut his := []i64{len: t}
	lp := unsafe { &i64(los.data) }
	if t > 1 {
		// piece 80 (pres_par): the keys read on the kept workers, a range of the kept rows each
		hp := unsafe { &i64(his.data) }
		fw_run(t, fn [l, kf, rows, all, kp, n, t, lp, hp] (w int) {
			a, b := fm_pres_keys(l, kf, rows, all, kp, n * w / t, n * (w + 1) / t)
			unsafe {
				lp[w] = a
				hp[w] = b
			}
		})
		lo = los[0]
		hi = his[0]
		for w in 1 .. t {
			lo = if los[w] < lo { los[w] } else { lo }
			hi = if his[w] > hi { his[w] } else { hi }
		}
		g_fm_pres_par++
	} else {
		lo, hi = fm_pres_keys(l, kf, rows, all, kp, 0, n)
	}
	mut sp := &SfProbe{}
	if u64(hi) - u64(lo) < sp_dense_span(n) {
		if fill && t > 1 {
			// piece 137 (pres_fill): the ranges' keys apart, each below the next — each worker
			// zeroes and writes the cells from its least key to the next range's
			mut apart := true
			for w in 0 .. t - 1 {
				if his[w] >= los[w + 1] {
					apart = false
					break
				}
			}
			if apart {
				cells := int(u64(hi) - u64(lo)) + 1
				mut dw := if g_st_fm { st_tab_un[u8](cells) } else { fa_unfilled[u8](cells) }
				dwp := unsafe { &u8(dw.data) }
				mut dups := []bool{len: t}
				bp := unsafe { &bool(dups.data) }
				fw_run(t, fn [dwp, kp, n, t, lo, cells, lp, bp] (w int) {
					unsafe {
						a := int(u64(lp[w]) - u64(lo))
						b := if w + 1 < t { int(u64(lp[w + 1]) - u64(lo)) } else { cells }
						bp[w] = fm_pres_fill(dwp, kp, n * w / t, n * (w + 1) / t, lo, a, b)
					}
				})
				g_fm_pres_fill++
				for dup in dups {
					if dup {
						return sp, true
					}
				}
				sp.dense = dw
				sp.dmin = lo
				g_sp_dense_probes++
				return sp, false
			}
		}
		mut d := if g_st_fm { st_tab[u8](int(u64(hi) - u64(lo)) + 1) } else { []u8{len: int(u64(hi) - u64(lo)) + 1} }
		unsafe {
			dp := &u8(d.data)
			for k in keys {
				off := int(u64(k) - u64(lo))
				if dp[off] != 0 {
					return sp, true
				}
				dp[off] = 1
			}
		}
		sp.dense = d
		sp.dmin = lo
		g_sp_dense_probes++
		return sp, false
	}
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	sp.mask = u64(size - 1)
	sp.ints = if g_st_fm { st_tab[i64](size) } else { []i64{len: size} }
	sp.used = if g_st_fm { st_tab[u8](size) } else { []u8{len: size} }
	unsafe {
		pi := &i64(sp.ints.data)
		pu := &u8(sp.used.data)
		for k in keys {
			mut s := int(fm_hash(k) & sp.mask)
			for pu[s] != 0 {
				if pi[s] == k {
					return sp, true
				}
				s = int((u64(s) + 1) & sp.mask)
			}
			pi[s] = k
			pu[s] = 1
		}
	}
	// cx-core-code#309 piece 109: a bit a key value beside the hash when the range allows it
	sp_make_bits(mut sp, n, lo, hi)
	return sp, false
}

// fm_entries answers the walker's entries of the map the pass builds — for each kept row, in order,
// its key (an int, a text, or the canonical image of an int tuple) and its value — or none for a
// kept row whose value the lookup misses (the walker's absent) or a tuple the image refuses. The
// lazy map's source (FmLazy) answers the same entries when a read first needs them.
fn fm_entries(l &cx.ShapedRecordList, kf int, kk int, tkf []int, rows []int, all bool, n int, vk int, vf int, lx FlExpr) ?[]cx.MapEntry {
	mut entries := []cx.MapEntry{cap: n}
	yes := cx.mk_bool(true)
	mut ci := 0
	mut lv := FlVec{}
	mut lv_ci := -1
	for k in 0 .. n {
		i := if all { k } else { rows[k] }
		for ci + 1 < l.chunks.len && l.starts[ci + 1] <= i {
			ci++
		}
		ch := l.chunks[ci]
		r := i - l.starts[ci]
		if vk == fm_value_kernel && lv_ci != ci {
			lv = fl_vec(ch, lx) or { return none }
			lv_ci = ci
		}
		// a kept row whose value the lookup misses: the walker's absent, its to build
		if vk == fm_value_kernel && lv.miss.len > 0 && lv.miss[r] {
			return none
		}
		v := if vk == fm_value_true {
			yes
		} else if vk == fm_value_field {
			ch.col(vf).cell(r)
		} else if vk == fm_value_kernel {
			lv.node(r)
		} else {
			ch.record(r)
		}
		kc := ch.col(kf)
		if tkf.len > 0 {
			// the walker's compound key: the sequence of the row's ints, by its canonical image
			mut parts := []cx.Node{cap: tkf.len}
			for f2 in tkf {
				parts << cx.mk_int(ch.col(f2).int_value(r))
			}
			ck_kind, ck_image := cx.map_key_id_of(cx.mk_sequence_node(cx.SequenceNode{ items: parts })) or {
				return none
			}
			if ck_kind != 'sequence' {
				return none
			}
			entries << cx.mk_entry_compound(ck_image, v)
		} else if kk == 1 {
			entries << cx.MapEntry{
				key_type:  .int_type
				key_value: cx.sv_of(kc.int_value(r))
				value:     v
			}
		} else {
			entries << cx.mk_entry(fj_text(kc, r), v)
		}
	}
	return entries
}

// fm_report fills the pass's plan record and its columns (the tuple key's fields, the kernel
// value's fields).
fn fm_report(mut pr PlanRun, l &cx.ShapedRecordList, keys []string, preds []SfPred, kf int, vk int, vf int, tkf []int, lx FlExpr) {
	fm_plan_report(mut pr, l, keys, preds, kf, vk, vf)
	for f2 in tkf {
		if keys[f2] !in pr.columns {
			pr.columns << keys[f2]
		}
	}
	if vk == fm_value_kernel {
		mut read := []bool{len: keys.len}
		lx.fl_fields_into(mut read)
		for i, k in keys {
			if read[i] && k !in pr.columns {
				pr.columns << k
			}
		}
	}
}

// FmLazy is a lazy map's source (cx-core-data map_lazy.v): the list, the kept rows, the key field
// and the value the pass read, so the entries are fm_entries' when a read first needs them. Its
// lookup table was made from the same rows without a miss, so fm_entries answers them.
struct FmLazy {
	l    &cx.ShapedRecordList
	kf   int
	tkf  []int // a tuple key's fields (fm_tuple_lookup_of's map); none for one key field
	rows []int
	all  bool
	n    int
	vk   int
	vf   int
	lx   FlExpr
}

fn (z FmLazy) lazy_entries() []cx.MapEntry {
	g_fm_lazy_entries++
	return fm_entries(z.l, z.kf, 1, z.tkf, z.rows, z.all, z.n, z.vk, z.vf, z.lx) or {
		panic('cx-core-code fused_map.v: a lazy map\'s entries missed a value its lookup table held')
	}
}

// fm_kept_miss_off (CX_FUSED_MAP_KEPT_MISS=0): a kernel value that misses on any row of a chunk,
// kept or not, leaves fm_lookup_of's table to the map's entries, as before (cx-core-code#309,
// fused_map_kept_miss_test.v; a measurement reads both).
const fm_kept_miss_off = os.getenv('CX_FUSED_MAP_KEPT_MISS') == '0'

// g_fm_dir_maps counts the lookup tables fm_lookup_of made indexed by the key itself
// (fused_map_dir_test.v). fm_dir_span: the widest key range, in values a key (+ 1,024), such a
// table takes — four bytes a value, where the hash holds two to four slots of twelve a key.
// fm_dir_off (CX_FUSED_MAP_DIR=0): the hash, as before (cx-core-code#309; a measurement reads both).
__global g_fm_dir_maps = u64(0)

const fm_dir_span = 8

const fm_dir_off = os.getenv('CX_FUSED_MAP_DIR') == '0'

// fm_lookup_of is the table fl_lookup_table makes of the map this pass builds — one int key per kept
// row, its value an int, float or text column's cell or a kernel's value (a lookup's or a slice's)
// — read from the columns: the keys' slots as fl_lookup_table places them, each value's index (a
// text's among the distinct texts, in first-seen order, its node the cell's). nil for a value
// fl_lookup_table refuses or does not hold (a decimal, a date, a bool) or a kept row whose kernel
// value misses, so the map's own entries answer as before; nil and true for a key two kept rows
// hold (cx-core-code#272: the table is the pass's distinct check — the walker's CXERMAP-DUPKEY).
fn fm_lookup_of(l &cx.ShapedRecordList, kf int, rows []int, all bool, n int, vk int, vf int, lx FlExpr) (&FlLookup, bool) {
	// cx-core-code#309 (TPC-H q12's $prio, q09's $oyear: 1.5 million order keys of 1 .. 6,000,000,
	// fm_lookup_of 24 ms of each query on the caller's thread, most of it the hash's placement):
	// keys whose range is at most fm_dir_span values a key take a table indexed by the key itself
	// (FlLookup.dir, as fa_int_to_map's) — no hash, no key cell, a key twice found at its own cell
	// cx-core-code#309: many kept rows over two or more chunks — the values read and the rows
	// placed by chunk ranges on the workers (fused_map_par.v), the same table; none for a value
	// the workers leave to this walk
	if !fm_par_off && n >= fm_par_min_rows {
		t := fused_workers(l.chunks.len)
		if t > 1 {
			if plk, pdup := fm_lookup_par(l, kf, rows, all, n, vk, vf, lx, t) {
				return plk, pdup
			}
		}
	}
	mut dirt := false
	mut dmin := i64(0)
	mut dspan := u64(0)
	if !fm_dir_off && n > 0 {
		mut kmin := i64(0)
		mut kmax := i64(0)
		mut first := true
		mut k0 := 0
		for ci, ch in l.chunks {
			lo := l.starts[ci]
			kc := ch.col(kf)
			if all {
				for r in 0 .. ch.rows {
					v := kc.int_value(r)
					if first || v < kmin {
						kmin = v
					}
					if first || v > kmax {
						kmax = v
					}
					first = false
				}
			} else {
				hi := lo + ch.rows
				for k0 < n && rows[k0] < hi {
					v := kc.int_value(rows[k0] - lo)
					if first || v < kmin {
						kmin = v
					}
					if first || v > kmax {
						kmax = v
					}
					first = false
					k0++
				}
			}
		}
		dspan = u64(kmax) - u64(kmin)
		dirt = !first && dspan < u64(fm_dir_span) * u64(n) + 1024
		dmin = kmin
	}
	mut size := 16
	for size < 2 * n && !dirt {
		size *= 2
	}
	mut p := &FlLookup{
		nk: 1
	}
	if dirt {
		p.dir = true
		p.dmin = dmin
		p.slot = []int{len: int(dspan) + 1}
	} else {
		p.mask = u64(size - 1)
		p.keys = []i64{len: size}
		p.slot = []int{len: size}
	}
	mut kind := 0 // 1 ints, 2 texts, 4 floats (fl_lookup_table's)
	mut tix := FmTextIx{}
	mut parts := []i64{len: 1}
	mut k := 0
	for ci, ch in l.chunks {
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut rs := []int{}
		if all {
			rs = []int{len: ch.rows, init: index}
		} else {
			for k < n && rows[k] < hi {
				rs << rows[k] - lo
				k++
			}
		}
		if rs.len == 0 {
			continue
		}
		kc := ch.col(kf)
		mut ck := 0
		mut tids := []int{} // per chunk text index (a dictionary entry's, or a kernel's lid): its ti
		mut col := &cx.Column(unsafe { nil })
		mut lv := FlVec{}
		if vk == fm_value_kernel {
			// a row the lookup misses leaves the pass only when it is kept (below): the rows a
			// [where [$present LOOKUP]] drops are the ones that miss (cx-core-code#309, q07's $ordn)
			lv = fl_vec(ch, lx) or { return unsafe { nil }, false }
			if lv.miss.len > 0 && fm_kept_miss_off {
				return unsafe { nil }, false
			}
			match lv.vk {
				.int_ { ck = 1 }
				.float_ { ck = 4 }
				.text {
					if lv.lids.len != ch.rows {
						return unsafe { nil }, false
					}
					ck = 2
					tids = []int{len: lv.ltxt.len, init: -1}
				}
				else { return unsafe { nil }, false }
			}
		} else {
			col = ch.col(vf)
			ckind := col.kind()
			st := col.scalar_type()
			if ckind == .integer && st == .int_type {
				ck = 1
			} else if ckind == .float64 && st == .float_type {
				ck = 4
			} else if (ckind == .dict || ckind == .utf8) && st == .string_type {
				ck = 2
				if ckind == .dict {
					dict := col.dictionary() or { return unsafe { nil }, false }
					tids = []int{len: dict.len(), init: -1}
				} else if p.texts.cap < n {
					// a utf8 column (a dictionary of more than fused_dict_carry entries dropped):
					// mostly distinct texts, so room for one a kept row
					mut tx := []string{cap: n}
					tx << p.texts
					p.texts = tx
					mut nx := []cx.Node{cap: n}
					nx << p.nodes
					p.nodes = nx
					tix.grow(p.texts, n)
				}
			} else {
				return unsafe { nil }, false
			}
		}
		if kind != 0 && kind != ck {
			return unsafe { nil }, false
		}
		kind = ck
		for r in rs {
			if lv.miss.len > 0 && lv.miss[r] {
				return unsafe { nil }, false // a kept row's value the walker reads absent: its to build
			}
			parts[0] = kc.int_value(r)
			mut s := 0
			if dirt {
				s = int(u64(parts[0]) - u64(dmin))
			} else {
				s = int(fl_lookup_hash(parts) & p.mask)
				for p.slot[s] != 0 && p.keys[s] != parts[0] {
					s = int((u64(s) + 1) & p.mask)
				}
			}
			if p.slot[s] != 0 {
				return unsafe { nil }, true // a key twice: the walker's to refuse (CXERMAP-DUPKEY)
			}
			if !dirt {
				p.keys[s] = parts[0]
			}
			if ck == 1 {
				p.ints << if vk == fm_value_kernel { lv.ints[r] } else { col.int_value(r) }
				p.slot[s] = p.ints.len
			} else if ck == 4 {
				p.flts << if vk == fm_value_kernel { lv.flts[r] } else { col.float_value(r) }
				p.slot[s] = p.flts.len
			} else {
				// a text: its index among the distinct texts, found once per dictionary entry (or
				// kernel value) of the chunk
				x := if vk == fm_value_kernel { lv.lids[r] } else if tids.len > 0 { col.dict_index(r) } else { -1 }
				mut ti := if x >= 0 { tids[x] } else { -1 }
				if ti < 0 && x < 0 {
					// a utf8 column's cell (cx-core-code#163, q18's c_name): its text read in place
					// (Column.text_at, no node), a node made only for a text not seen before
					found, h := tix.find(p.texts, col.text_at(r))
					ti = found
					if ti < 0 {
						node := col.cell(r)
						g_fm_text_cells++
						if !node.is_scalar_node() || node.scalar_kind() != .string_type
							|| node.scalar_value().kind() != .string_kind {
							return unsafe { nil }, false
						}
						ti = p.texts.len
						tix.slot[h] = ti + 1
						p.texts << node.scalar_value().string_value()
						p.nodes << node
					}
				} else if ti < 0 {
					node := if vk == fm_value_kernel { lv.dnode[x] } else { col.cell(r) }
					if !node.is_scalar_node() || node.scalar_kind() != .string_type
						|| node.scalar_value().kind() != .string_kind {
						return unsafe { nil }, false
					}
					t := node.scalar_value().string_value()
					found, h := tix.find(p.texts, t)
					ti = found
					if ti < 0 {
						ti = p.texts.len
						tix.slot[h] = ti + 1
						p.texts << t
						p.nodes << node
					}
					tids[x] = ti
				}
				p.slot[s] = ti + 1
			}
		}
	}
	if kind == 0 {
		return unsafe { nil }, false
	}
	p.text = kind == 2
	p.flt = kind == 4
	if dirt {
		g_fm_dir_maps++
	}
	return p, false
}

// g_fm_text_rows counts the text value maps answered as a lazy map with a row table beside it
// (piece 87, fused_text_rows_test.v), g_fm_text_rows_filled the text tables made from one for a
// kernel's read. fm_text_rows_env_off (CX_FUSED_TEXT_ROWS=0) and g_fm_text_rows_off (a test's):
// the text table at once, as before (cx-core-code#309; a measurement reads both).
__global g_fm_text_rows = u64(0)
__global g_fm_text_rows_filled = u64(0)
__global g_fm_text_rows_off = false

const fm_text_rows_env_off = os.getenv('CX_FUSED_TEXT_ROWS') == '0'

// fm_text_utf8 reports whether field `vf` is a utf8 column of texts with no null cell in every
// chunk of `l` — mostly distinct texts (a dictionary dropped), the table's text part one cell a row.
fn fm_text_utf8(l &cx.ShapedRecordList, vf int) bool {
	if vf < 0 || l.chunks.len == 0 {
		return false
	}
	for ch in l.chunks {
		col := ch.col(vf)
		if col.kind() != .utf8 || col.scalar_type() != .string_type || !col.all_valid() {
			return false
		}
	}
	return true
}

// fm_text_row_cell answers the text node of list row `r`'s field `vf` (the cell the map's entry
// holds), or none for a cell that is not a text.
fn fm_text_row_cell(l &cx.ShapedRecordList, vf int, r int) ?cx.Node {
	if r < 0 || r >= l.len() {
		return none
	}
	// the chunk holding row r: the last start at or below it
	mut lo := 0
	mut hi := l.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if l.starts[mid] <= r {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	node := l.chunks[lo].col(vf).cell(r - l.starts[lo])
	if !node.is_scalar_node() || node.scalar_kind() != .string_type
		|| node.scalar_value().kind() != .string_kind {
		return none
	}
	return node
}

// fl_text_rows_fill makes text value map table `lk`'s text table from its row table (fm_lookup_of's,
// the table the map had before piece 87) and drops the row table; false where fm_lookup_of makes
// none (the map's entries answer then).
fn fl_text_rows_fill(lk &FlLookup) bool {
	z := lk.trow
	if isnil(z) {
		return true
	}
	z.mu.lock()
	defer {
		z.mu.unlock()
	}
	if isnil(lk.trow) {
		return true
	}
	t, _ := fm_lookup_of(z.l, z.kf, z.rows, z.all, z.n, fm_value_field, lk.tvf, FlExpr{})
	if isnil(t) {
		return false
	}
	mut m := unsafe { lk }
	m.nk = t.nk
	m.mask = t.mask
	m.keys = t.keys
	m.slot = t.slot
	m.texts = t.texts
	m.nodes = t.nodes
	m.dir = t.dir
	m.dmin = t.dmin
	m.dbits = t.dbits
	m.drank = t.drank
	m.dspan = t.dspan
	m.drix = t.drix
	m.text = t.text
	m.flt = t.flt
	m.trow = unsafe { nil }
	g_fm_text_rows_filled++
	return true
}

// FmTextIx is fm_lookup_of's index of the distinct texts it has placed: open addressing by a text's
// bytes (wyhash), each slot the text's index + 1 in the table's `texts` (cx-core-code#163: a V map
// of strings copied each key and rehashed as it grew — most of q18's $names over 150,000 names).
struct FmTextIx {
mut:
	slot []int
	mask u64
}

// find answers text t's index in `texts` (or -1) and the slot it sits in (or would): the slot a
// caller that appends t to `texts` sets to its index + 1. The index stays at most half full.
fn (mut ix FmTextIx) find(texts []string, t string) (int, int) {
	if 2 * (texts.len + 1) > ix.slot.len {
		ix.grow(texts, texts.len + 1)
	}
	mut h := hash.wyhash_c(t.str, u64(t.len), 0) & ix.mask
	for {
		v := ix.slot[h]
		if v == 0 {
			return -1, int(h)
		}
		if texts[v - 1] == t {
			return v - 1, int(h)
		}
		h = (h + 1) & ix.mask
	}
	return -1, 0
}

// grow makes room for `want` texts at most half full, `texts` placed again.
fn (mut ix FmTextIx) grow(texts []string, want int) {
	mut size := 64
	for size < 2 * want {
		size *= 2
	}
	if size <= ix.slot.len {
		return
	}
	ix.slot = []int{len: size}
	ix.mask = u64(size - 1)
	for i, t in texts {
		mut h := hash.wyhash_c(t.str, u64(t.len), 0) & ix.mask
		for ix.slot[h] != 0 {
			h = (h + 1) & ix.mask
		}
		ix.slot[h] = i + 1
	}
}

// fm_value_of answers what a yield-map's value is — fm_value_true for the literal `true`,
// fm_value_field and its field for `$bind.F` of a column with no null or absent cell,
// fm_value_record for `$bind` — or -1.
fn fm_value_of(v cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList) (int, int) {
	if v is cx.ProgramLiteral {
		lit := v as cx.ProgramLiteral
		if lit.kind == .bool_lit && lit.bool_val() {
			return fm_value_true, -1
		}
		return -1, -1
	}
	if v !is cx.ProgramBinding {
		return -1, -1
	}
	b := v as cx.ProgramBinding
	if b.name == bind && b.path().len == 0 && b.type_test() == '' && !b.is_rest() {
		return fm_value_record, -1
	}
	j := fl_field_of(v, bind, keys)
	if j < 0 {
		return -1, -1
	}
	for ch in l.chunks {
		if !ch.col(j).all_valid() {
			return -1, -1
		}
	}
	return fm_value_field, j
}

// fm_keys_distinct reports whether the kept rows' keys (every row's when `all`) are distinct, as
// the walker's map requires (CXERMAP-DUPKEY): ints by value in an open-addressing table, texts by
// their NFC form, the string key's identity (for_map_entries).
fn fm_keys_distinct(l &cx.ShapedRecordList, kf int, kk int, rows []int, all bool) bool {
	n := if all { l.len() } else { rows.len }
	if kk == 1 {
		mut size := 16
		for size < 2 * n {
			size *= 2
		}
		mask := u64(size - 1)
		mut slots := []i64{len: size}
		mut used := []bool{len: size}
		mut ci := 0
		for k in 0 .. n {
			i := if all { k } else { rows[k] }
			for ci + 1 < l.chunks.len && l.starts[ci + 1] <= i {
				ci++
			}
			v := l.chunks[ci].col(kf).int_value(i - l.starts[ci])
			mut s := int(fm_hash(v) & mask)
			for used[s] {
				if slots[s] == v {
					return false
				}
				s = int((u64(s) + 1) & mask)
			}
			used[s] = true
			slots[s] = v
		}
		return true
	}
	mut seen := map[string]bool{}
	mut ci := 0
	for k in 0 .. n {
		i := if all { k } else { rows[k] }
		for ci + 1 < l.chunks.len && l.starts[ci + 1] <= i {
			ci++
		}
		t := cx.cx_nfc_name(fj_text(l.chunks[ci].col(kf), i - l.starts[ci]))
		if t in seen {
			return false
		}
		seen[t] = true
	}
	return true
}

// fm_hash mixes an int key (the 64-bit finalizer of MurmurHash3).
@[inline]
fn fm_hash(v i64) u64 {
	mut x := u64(v)
	x ^= x >> 33
	x *= u64(0xff51afd7ed558ccd)
	x ^= x >> 33
	x *= u64(0xc4ceb9fe1a85ec53)
	x ^= x >> 33
	return x
}

// fm_plan_report fills the plan record (cx:plan-report, columnar.md §5.8): the generator a
// `:scan`, each [where] a `:filter`, the yield-map a `:map-build`; the columns the [where]s read,
// then the key's, then the value's (every column for the record).
fn fm_plan_report(mut pr PlanRun, l &cx.ShapedRecordList, keys []string, preds []SfPred, kf int, vk int, vf int) {
	pr.fused = true
	pr.cores = fused_workers(l.chunks.len)
	pr.set(0, 'kernel', 'scan')
	for i in 0 .. preds.len {
		pr.set(i + 1, 'kernel', sf_pred_kernel(preds[i]))
	}
	pr.set(preds.len + 1, 'kernel', 'map-build')
	mut cols := []string{}
	for pd in preds {
		for pf in sf_pred_fields(pd) {
			if keys[pf] !in cols {
				cols << keys[pf]
			}
		}
	}
	if keys[kf] !in cols {
		cols << keys[kf]
	}
	if vk == fm_value_field && keys[vf] !in cols {
		cols << keys[vf]
	}
	if vk == fm_value_record {
		for k in keys {
			if k !in cols {
				cols << k
			}
		}
	}
	pr.columns = cols
}

// fm_tuple_key_of answers a [yield-map]'s key that is a tuple ( $bind.F1, $bind.F2, … ) of two or
// more int fields with no null or absent cell (lever 16: TPC-H q9's ($x.ps_partkey, $x.ps_suppkey)),
// its fields in order; or none.
fn fm_tuple_key_of(y cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList) ?[]int {
	if y !is cx.ProgramLiteral {
		return none
	}
	lit := y as cx.ProgramLiteral
	if lit.kind != .sequence_lit || lit.items().len < 2 {
		return none
	}
	mut fs := []int{cap: lit.items().len}
	for it in lit.items() {
		f := fl_field_of(it, bind, keys)
		if f < 0 || fj_key_kind(l, f) != 1 {
			return none
		}
		fs << f
	}
	return fs
}

// g_fm_tuple_maps counts the maps of an int tuple key the pass answered as a lazy map with its
// lookup table beside it (fm_tuple_lookup_of; fused_map_tuple_test.v). fm_tuple_off
// (CX_FUSED_MAP_TUPLE=0) and g_fm_tuple_off (a test's): such a map is made eagerly, its table read
// from the entries' key images, as before (cx-core-code#309; a measurement reads both).
__global g_fm_tuple_maps = u64(0)
__global g_fm_tuple_off = false

const fm_tuple_off = os.getenv('CX_FUSED_MAP_TUPLE') == '0'

// fm_tuple_lookup_of is the table fl_lookup_table makes of the map this pass builds for a tuple
// key — each kept row's tuple of ints (fields `tkf`) to its value, an int or float column's cell or
// a kernel's int or float value — read from the columns: the tuples' slots as fl_lookup_table
// places them (fl_lookup_hash, nk = tkf.len), the values in kept-row order. nil for a value of
// another kind (a text, a decimal) or a kept row whose kernel value misses, so the map's own
// entries answer as before; nil and true for a tuple two kept rows hold (the walker's
// CXERMAP-DUPKEY).
@[direct_array_access]
fn fm_tuple_lookup_of(l &cx.ShapedRecordList, tkf []int, rows []int, all bool, n int, vk int, vf int, lx FlExpr) (&FlLookup, bool) {
	nk := tkf.len
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut p := &FlLookup{
		nk:   nk
		mask: u64(size - 1)
		keys: []i64{len: size * nk}
		slot: []int{len: size}
	}
	mut kind := 0 // 1 ints, 4 floats (fl_lookup_table's)
	mut parts := []i64{len: nk}
	mut kcs := []&cx.Column{len: nk, init: unsafe { nil }}
	mut k := 0
	for ci, ch in l.chunks {
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut ke := k
		if all {
			ke = k + ch.rows
		} else {
			for ke < n && rows[ke] < hi {
				ke++
			}
		}
		if ke == k {
			continue
		}
		mut ck := 0
		mut col := &cx.Column(unsafe { nil })
		mut lv := FlVec{}
		if vk == fm_value_kernel {
			lv = fl_vec(ch, lx) or { return unsafe { nil }, false }
			if lv.miss.len > 0 && fm_kept_miss_off {
				return unsafe { nil }, false
			}
			if lv.vk == .int_ {
				ck = 1
			} else if lv.vk == .float_ {
				ck = 4
			} else {
				return unsafe { nil }, false
			}
		} else {
			col = ch.col(vf)
			ckind := col.kind()
			st := col.scalar_type()
			if ckind == .integer && st == .int_type {
				ck = 1
			} else if ckind == .float64 && st == .float_type {
				ck = 4
			} else {
				return unsafe { nil }, false
			}
		}
		if kind != 0 && kind != ck {
			return unsafe { nil }, false
		}
		kind = ck
		for q in 0 .. nk {
			kcs[q] = ch.col(tkf[q])
		}
		for x in k .. ke {
			row := if all { x - k } else { rows[x] - lo }
			if lv.miss.len > 0 && lv.miss[row] {
				return unsafe { nil }, false // a kept row's value the walker reads absent
			}
			for q in 0 .. nk {
				parts[q] = kcs[q].int_value(row)
			}
			mut s := int(fl_lookup_hash(parts) & p.mask)
			for p.slot[s] != 0 && !fl_lookup_key_is(p, s, parts) {
				s = int((u64(s) + 1) & p.mask)
			}
			if p.slot[s] != 0 {
				return unsafe { nil }, true // a tuple twice: the walker's to refuse
			}
			for q in 0 .. nk {
				p.keys[s * nk + q] = parts[q]
			}
			if ck == 1 {
				p.ints << if vk == fm_value_kernel { lv.ints[row] } else { col.int_value(row) }
				p.slot[s] = p.ints.len
			} else {
				p.flts << if vk == fm_value_kernel { lv.flts[row] } else { col.float_value(row) }
				p.slot[s] = p.flts.len
			}
		}
		k = ke
	}
	if kind == 0 {
		return unsafe { nil }, false
	}
	p.flt = kind == 4
	return p, false
}

// fm_tuple_keys_distinct reports whether the kept rows' tuple keys (every row's when `all`) are
// distinct, as the walker's map requires (CXERMAP-DUPKEY): their ints compared part by part in an
// open-addressing table (fl_lookup_hash, the lookup's mix).
fn fm_tuple_keys_distinct(l &cx.ShapedRecordList, fs []int, rows []int, all bool) bool {
	n := if all { l.len() } else { rows.len }
	nk := fs.len
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mask := u64(size - 1)
	mut slots := []i64{len: size * nk}
	mut used := []bool{len: size}
	mut parts := []i64{len: nk}
	mut ci := 0
	for k in 0 .. n {
		i := if all { k } else { rows[k] }
		for ci + 1 < l.chunks.len && l.starts[ci + 1] <= i {
			ci++
		}
		ch := l.chunks[ci]
		r := i - l.starts[ci]
		for q, f in fs {
			parts[q] = ch.col(f).int_value(r)
		}
		mut s := int(fl_lookup_hash(parts) & mask)
		for used[s] {
			mut same := true
			for q in 0 .. nk {
				if slots[s * nk + q] != parts[q] {
					same = false
					break
				}
			}
			if same {
				return false
			}
			s = int((u64(s) + 1) & mask)
		}
		used[s] = true
		for q in 0 .. nk {
			slots[s * nk + q] = parts[q]
		}
	}
	return true
}

// FmRec is a record map's source (cx-core-code#163, TPC-H q16's [yield-map $p.p_partkey $p]): the
// list, its int key field, its field names and the pass's kept rows. A field lookup of the map
// ([$map:get $M K].F) reads the table fm_rec_table makes of field F's column over the kept rows,
// as fl_lookup_table would read each entry's record field: one key per kept row (distinct — the
// pass checked), the key slots placed once (`pos`: kept row k's slot) and shared by every field's
// table, each field's table kept in `tabs`.
@[heap]
struct FmRec {
	l    &cx.ShapedRecordList = unsafe { nil }
	kf   int
	keys []string
	rows []int
	all  bool
	n    int
mut:
	mu   &sync.Mutex = unsafe { nil }
	mask u64
	ks   []i64
	pos  []int
	kof  []int // slot -> the kept row it holds (pos's inverse), -1 for an empty slot
	// st: the map is the binding the rule admitted (g_st_fm when it was built, piece P23) — its key
	// slots are a table of that map, the statement's arena's (fm_rec_place_fast)
	st bool
	tabs map[string]&FlLookup
	nope map[string]bool
}

// fm_rec_table answers the lookup table of field `field` of record map source `z`, or none for a
// field the records do not hold or a column fl_lookup_table's entry read would refuse or read
// otherwise (a null or absent cell, a decimal, a date, a bool): the map's entries answer then.
fn fm_rec_table(mut z FmRec, field string) ?&FlLookup {
	z.mu.lock()
	defer {
		z.mu.unlock()
	}
	if t := z.tabs[field] {
		return t
	}
	if field in z.nope {
		return none
	}
	t := fm_rec_make(mut z, field) or {
		z.nope[field] = true
		return none
	}
	z.tabs[field] = t
	return t
}

// fm_rec_place places record map source `z`'s key slots once (fl_lookup_table's hash and probe
// order): `ks` the keys, `pos` each kept row's slot, `kof` each slot's kept row. False for a key two
// kept rows hold (the pass refused such a map). The caller holds z.mu.
fn fm_rec_place(mut z FmRec) bool {
	if z.pos.len > 0 || z.n == 0 {
		return true
	}
	mut size := 16
	for size < 2 * z.n {
		size *= 2
	}
	mask := u64(size - 1)
	if !fm_rec_place_fast_env_off && !g_fm_rec_place_fast_off {
		return fm_rec_place_fast(mut z, size, mask)
	}
	mut ks := []i64{len: size}
	mut kof := []int{len: size, init: -1}
	mut pos := []int{len: z.n}
	mut parts := []i64{len: 1}
	mut k := 0
	for ci, ch in z.l.chunks {
		lo := z.l.starts[ci]
		hi := lo + ch.rows
		kc := ch.col(z.kf)
		for k < z.n {
			i := if z.all { k } else { z.rows[k] }
			if i >= hi {
				break
			}
			parts[0] = kc.int_value(i - lo)
			mut s := int(fl_lookup_hash(parts) & mask)
			for kof[s] >= 0 && ks[s] != parts[0] {
				s = int((u64(s) + 1) & mask)
			}
			if kof[s] >= 0 {
				return false
			}
			kof[s] = k
			ks[s] = parts[0]
			pos[k] = s
			k++
		}
	}
	z.mask = mask
	z.ks = ks
	z.kof = kof
	z.pos = pos
	g_fm_rec_keys++
	return true
}

// g_fm_rec_place_fast counts the record maps whose key slots fm_rec_place_fast placed (piece 85,
// fused_map_rec_lazy_test.v). fm_rec_place_fast_env_off (CX_FUSED_REC_PLACE_FAST=0) and
// g_fm_rec_place_fast_off (a test's): the slot table filled an element at a time, as before.
__global g_fm_rec_place_fast = u64(0)
__global g_fm_rec_place_fast_off = false

const fm_rec_place_fast_env_off = os.getenv('CX_FUSED_REC_PLACE_FAST') == '0'

// fm_rec_place_fast is fm_rec_place's placement into a table of `size` slots (`mask` size - 1),
// the same slots: the empty marks (-1) set by one memset, the keys and the rows' slots written
// where they are placed (no zero fill: a key slot is read only where its mark is set), the key
// read at the column's width where it is a plain int column, every index unchecked
// (cx-core-code#309 piece 85: q10's $cust, 150,000 keys a query). The caller holds z.mu.
@[direct_array_access]
fn fm_rec_place_fast(mut z FmRec, size int, mask u64) bool {
	// piece P23 (slice G): an admitted map's slots are the statement's arena's (z.st)
	mut ks := if z.st { sg_un[i64](size) } else { fa_unfilled[i64](size) }
	mut kof := if z.st { sg_un[int](size) } else { fa_unfilled[int](size) }
	unsafe { C.memset(kof.data, 0xff, usize(size) * sizeof(int)) }
	mut pos := if z.st { sg_un[int](z.n) } else { fa_unfilled[int](z.n) }
	pks := unsafe { &i64(ks.data) }
	pkof := unsafe { &int(kof.data) }
	ppos := unsafe { &int(pos.data) }
	mut k := 0
	for ci, ch in z.l.chunks {
		lo := z.l.starts[ci]
		hi := lo + ch.rows
		kc := ch.col(z.kf)
		kw := kc.width()
		kp := kc.values_ptr()
		direct := kc.kind() == .integer && kw in [1, 2, 4, 8] && !isnil(kp) && kc.all_valid()
		for k < z.n {
			i := if z.all { k } else { z.rows[k] }
			if i >= hi {
				break
			}
			v := if direct { fa_int_cell(kp, kw, i - lo) } else { kc.int_value(i - lo) }
			mut s := int(fm_hash(v) & mask)
			unsafe {
				for pkof[s] >= 0 && pks[s] != v {
					s = int((u64(s) + 1) & mask)
				}
				if pkof[s] >= 0 {
					return false
				}
				pkof[s] = k
				pks[s] = v
				ppos[k] = s
			}
			k++
		}
	}
	z.mask = mask
	z.ks = ks
	z.kof = kof
	z.pos = pos
	g_fm_rec_keys++
	g_fm_rec_place_fast++
	return true
}

// fm_rec_rows places record map source `z`'s key slots if no field table has yet (fm_rec_place), so
// fm_rec_row reads them; false for a map of no rows or a key two kept rows hold.
fn fm_rec_rows(mut z FmRec) bool {
	z.mu.lock()
	defer {
		z.mu.unlock()
	}
	return z.n > 0 && fm_rec_place(mut z) && z.kof.len > 0
}

// fm_rec_row answers the list row of the record that record map source `z` holds under int key
// `key`, or -1 for a key the map does not hold. `parts` is the caller's one-cell scratch; the key
// slots are placed (fm_rec_rows).
@[direct_array_access]
fn fm_rec_row(z &FmRec, key i64, mut parts []i64) int {
	parts[0] = key
	mut s := int(fl_lookup_hash(parts) & z.mask)
	for z.kof[s] >= 0 {
		if z.ks[s] == key {
			k := z.kof[s]
			return if z.all { k } else { z.rows[k] }
		}
		s = int((u64(s) + 1) & z.mask)
	}
	return -1
}

fn fm_rec_make(mut z FmRec, field string) ?&FlLookup {
	j := z.keys.index(field)
	if j < 0 {
		return none
	}
	mut ck := 0 // 1 ints, 2 texts, 4 floats (fl_lookup_table's kinds)
	for ch in z.l.chunks {
		col := ch.col(j)
		if !col.all_valid() {
			return none
		}
		ckind := col.kind()
		st := col.scalar_type()
		k := if ckind == .integer && st == .int_type {
			1
		} else if ckind == .float64 && st == .float_type {
			4
		} else if (ckind == .dict || ckind == .utf8) && st == .string_type {
			2
		} else {
			0
		}
		if k == 0 || (ck != 0 && ck != k) {
			return none
		}
		ck = k
	}
	if ck == 0 {
		return none
	}
	if !fm_rec_place(mut z) {
		return none // a key twice: the pass refused such a map
	}
	if z.n == 0 {
		return none
	}
	mut p := &FlLookup{
		nk:   1
		mask: z.mask
		keys: z.ks
		slot: []int{len: z.ks.len}
	}
	mut tix := map[string]int{}
	mut k := 0
	for ci, ch in z.l.chunks {
		lo := z.l.starts[ci]
		hi := lo + ch.rows
		col := ch.col(j)
		mut tids := []int{}
		if ck == 2 && col.kind() == .dict {
			dict := col.dictionary() or { return none }
			tids = []int{len: dict.len(), init: -1}
		}
		for k < z.n {
			i := if z.all { k } else { z.rows[k] }
			if i >= hi {
				break
			}
			r := i - lo
			s := z.pos[k]
			k++
			if ck == 1 {
				p.ints << col.int_value(r)
				p.slot[s] = p.ints.len
			} else if ck == 4 {
				p.flts << col.float_value(r)
				p.slot[s] = p.flts.len
			} else {
				// a text: its index among the distinct texts in first-seen order, found once per
				// dictionary entry of the chunk (fm_lookup_of's)
				x := if tids.len > 0 { col.dict_index(r) } else { -1 }
				mut ti := if x >= 0 { tids[x] } else { -1 }
				if ti < 0 {
					node := col.cell(r)
					if !node.is_scalar_node() || node.scalar_kind() != .string_type
						|| node.scalar_value().kind() != .string_kind {
						return none
					}
					t := node.scalar_value().string_value()
					ti = tix[t] or { -1 }
					if ti < 0 {
						ti = p.texts.len
						tix[t] = ti
						p.texts << t
						p.nodes << node
					}
					if x >= 0 {
						tids[x] = ti
					}
				}
				p.slot[s] = ti + 1
			}
		}
	}
	p.text = ck == 2
	p.flt = ck == 4
	g_fm_rec_tables++
	return p
}
