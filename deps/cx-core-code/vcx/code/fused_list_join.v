@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_list_join.v — an inner [join] before the barrier of the grouped pass (cx pivots,
// cx-core-code#251; code.md §7.2; the grouped pass is fused_list.v).
//
//   [?for [in $l $li] [join $orders on [= $l.l_orderkey $o.o_orderkey] as=o]
//         [where [>= $o.o_orderdate "1994-01-01"]] [= $rev …] [group-by $o.o_custkey] REST…]
//
// A [join] whose source is a binding of a shaped record list, whose on-condition is [= A $o.K]
// (`=` the builtin) with K a column of that list holding an int in every row and no key twice, and
// with A an int field of the row, an int-valued lookup, or an int field of an earlier such join,
// matches each row with at most one record: the walker's frame for the row, if any, binds that
// record. The pass reads it so: K's column is hashed once to its rows (FlJoinKeys); each field
// $o.F the clauses before the barrier read, an int or a text column of the list, is a lookup
// column of the chunk (fused_lookup.v's FlLookup over the shared hash, the field's values by row);
// the rows whose key the hash does not hold are dropped from the kept rows before the key and sum
// kernels read them (fl_scan); and each group's representative binds the join's name to the
// record its first row matched, found by A evaluated on that frame. Anything else — a left join,
// a source that is not such a list, a key column with a null, a non-int or a repeated key, an A
// that reads a binding — answers none at the plan, and the walker runs the comprehension
// (for_join_frames). A [join] after the barrier runs in the rest over the representatives, as the
// walker's (for_join_frames).

__global (
	// g_fused_list_join_runs: the comprehensions with a [join] the grouped pass has answered (a
	// test reads it)
	g_fused_list_join_runs u64
)

// FlJoinKeys is a join key column hashed to its rows: open addressing over `keys`, `slot` 0 an
// empty slot, r + 1 the key at row r of the list.
@[heap]
struct FlJoinKeys {
mut:
	mask u64
	keys []i64
	slot []int
}

// fl_jk_find answers the row holding key `v`, or -1.
@[direct_array_access; inline]
fn fl_jk_find(k &FlJoinKeys, v i64) int {
	mut s := int(fm_hash(v) & k.mask)
	for k.slot[s] != 0 {
		if k.keys[s] == v {
			return k.slot[s] - 1
		}
		s = int((u64(s) + 1) & k.mask)
	}
	return -1
}

// FlJoin is one planned [join]: its name, the generator's clause, the row side A of its
// on-condition (evaluated for each representative), the list and its key hash, and the presence
// kernel (a lookup over the hash whose missing rows are the rows the join drops).
struct FlJoin {
	bind  string
	at    int
	probe cx.ProgramNode
	b     &cx.ShapedRecordList = unsafe { nil }
	jk    &FlJoinKeys        = unsafe { nil }
	pres  FlExpr
}

// fl_list_keys answers the one key vector of a list's record chunks, or none.
fn fl_list_keys(l &cx.ShapedRecordList) ?[]string {
	if l.chunks.len == 0 || !l.chunks[0].is_records() {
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

// fl_bound_index answers the kernel index of a binding read: a plain name among `names`, or a
// joined record's field `$o.F`, registered as `o.F`; -1 for anything else.
fn fl_bound_index(b cx.ProgramBinding, names []string) int {
	if b.type_test() != '' || b.is_rest() {
		return -1
	}
	if b.path().len == 0 {
		return names.index(b.name)
	}
	if b.path().len != 1 {
		return -1
	}
	st := b.path()[0]
	if st.kind != .member || st.predicates.len > 0 || st.computed_name != '' {
		return -1
	}
	return names.index('${b.name}.${st.name}')
}

// fl_join_fields_into collects the fields `$name.F` node `n` reads; false when it holds a form the
// walk does not open (then every field is taken).
fn fl_join_fields_into(n cx.ProgramNode, name string, mut out map[string]bool) bool {
	match n {
		cx.ProgramBinding {
			if n.name == name && n.path().len > 0 {
				st := n.path()[0]
				if st.kind != .member || st.computed_name != '' {
					return false
				}
				out[st.name] = true
			}
			return true
		}
		cx.ProgramCall {
			for a in n.args() {
				if !fl_join_fields_into(a, name, mut out) {
					return false
				}
			}
			return true
		}
		cx.ProgramLiteral {
			for a in n.items() {
				if !fl_join_fields_into(a, name, mut out) {
					return false
				}
			}
			for a in n.attrs() {
				if !fl_join_fields_into(a.value, name, mut out) {
					return false
				}
			}
			return true
		}
		else {
			return !refs_binding(n, name)
		}
	}
}

// fl_jk_build hashes int column `kf` of list `b` to its rows; none for a null, a non-int column or
// a key held twice (the walker's frame per match).
fn fl_jk_build(b &cx.ShapedRecordList, kf int) ?&FlJoinKeys {
	n := b.len()
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut k := &FlJoinKeys{
		mask: u64(size - 1)
		keys: []i64{len: size}
		slot: []int{len: size}
	}
	mut row := 0
	for ch in b.chunks {
		c := ch.col(kf)
		if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type {
			return none
		}
		for i in 0 .. ch.rows {
			v := c.int_value(i)
			mut s := int(fm_hash(v) & k.mask)
			for k.slot[s] != 0 {
				if k.keys[s] == v {
					return none
				}
				s = int((u64(s) + 1) & k.mask)
			}
			k.keys[s] = v
			k.slot[s] = row + i + 1
		}
		row += ch.rows
	}
	return k
}

// fl_join_lookup reads field `f` of list `b` by row into a lookup over hash `jk`: an int column's
// values, or a text column's (each distinct text one node); none for any other column or a null.
fn fl_join_lookup(b &cx.ShapedRecordList, jk &FlJoinKeys, f int) ?&FlLookup {
	mut p := &FlLookup{
		jk: unsafe { jk }
	}
	mut kind := 0 // 1 ints, 2 texts
	mut tix := map[string]int{}
	for ch in b.chunks {
		c := ch.col(f)
		if !c.all_valid() {
			return none
		}
		k := c.kind()
		st := c.scalar_type()
		if k == .integer && st == .int_type {
			if kind == 2 {
				return none
			}
			kind = 1
			for i in 0 .. ch.rows {
				p.ints << c.int_value(i)
			}
		} else if (k == .dict || k == .utf8) && st == .string_type {
			if kind == 1 {
				return none
			}
			kind = 2
			if k == .dict {
				d := c.dictionary()?
				mut dmap := []int{len: d.len()}
				for x in 0 .. d.len() {
					t := d.text_at(x)
					mut ti := tix[t] or { -1 }
					if ti < 0 {
						ti = p.texts.len
						tix[t] = ti
						p.texts << t
						p.nodes << d.cell(x)
					}
					dmap[x] = ti
				}
				for i in 0 .. ch.rows {
					p.tids << dmap[c.dict_index(i)]
				}
			} else {
				for i in 0 .. ch.rows {
					t := c.text_at(i)
					mut ti := tix[t] or { -1 }
					if ti < 0 {
						ti = p.texts.len
						tix[t] = ti
						p.texts << t
						p.nodes << c.cell(i)
					}
					p.tids << ti
				}
			}
		} else {
			return none
		}
	}
	if kind == 0 {
		return none
	}
	p.text = kind == 2
	return p
}

// fl_join_of plans the [join] whose generator is clauses[j] (its on-filter clauses[j + 1]) of a
// grouped pass over list `l` walked by `bind`: its fields the clauses up to the barrier read are
// registered as lookup kernels (`o.F` in `names`, the generator's position in `bind_at`, never
// needed by a representative), and the join answered; none when it is not that shape.
fn fl_join_of(f cx.ProgramForComp, j int, barrier int, bind string, keys []string, l &cx.ShapedRecordList, mut names []string, mut exprs []FlExpr, mut bind_at []int, jbinds []string, env &MatchEnv) ?FlJoin {
	c := f.clauses[j]
	if !c.join || c.join_left || c.bind == '' || c.bind == '_' || c.bind == bind
		|| c.bind in jbinds || names.any(it == c.bind) {
		return none
	}
	if _ := c.pattern {
		return none
	}
	if _ := c.expr {
		return none
	}
	if j + 1 >= barrier || !f.clauses[j + 1].join_on || f.clauses[j + 1].kind != .filter {
		return none
	}
	if _ := f.clauses[j + 1].pattern {
		return none
	}
	cond := f.clauses[j + 1].expr or { return none }
	if fused_name_rebound('=', env) {
		return none
	}
	src := c.source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' || sb.is_rest() || sb.name == c.bind
		|| names.any(it == sb.name) {
		return none
	}
	bside, pside := join_eq_sides(cond, c.bind) or { return none }
	if bside !is cx.ProgramBinding {
		return none
	}
	bb := bside as cx.ProgramBinding
	if bb.name != c.bind || bb.path().len != 1 || bb.type_test() != '' || bb.is_rest() {
		return none
	}
	kst := bb.path()[0]
	if kst.kind != .member || kst.predicates.len > 0 || kst.computed_name != '' {
		return none
	}
	// the row side is evaluated on each representative right after the generator binds its row:
	// it may read the row and earlier joins' records, never a binding
	for nm in names {
		if !nm.contains('.') && prog_reads_name(pside, nm) {
			return none
		}
	}
	kid := fl_lookup_key_of(pside, bind, keys, l, names, exprs, env)?
	sv := env.bind_get(sb.name) or { return none }
	b := sv.shaped_record_list() or { return none }
	if b.len() == 0 {
		return none
	}
	bkeys := fl_list_keys(b)?
	kf := bkeys.index(kst.name)
	if kf < 0 {
		return none
	}
	jk := fl_jk_build(b, kf)?
	// the fields the clauses up to the barrier (and the key) read
	mut want := map[string]bool{}
	mut all := false
	for x in j + 2 .. barrier + 1 {
		if x >= f.clauses.len {
			break
		}
		if e := f.clauses[x].expr {
			if !fl_join_fields_into(e, c.bind, mut want) {
				all = true
			}
		}
	}
	for x, nm in bkeys {
		if !all && nm !in want {
			continue
		}
		lk := fl_join_lookup(b, jk, x) or { continue }
		names << '${c.bind}.${nm}'
		exprs << FlExpr{
			lk:   lk
			kids: [kid]
		}
		bind_at << j
	}
	return FlJoin{
		bind:  c.bind
		at:    j
		probe: pside
		b:     b
		jk:    jk
		pres:  FlExpr{
			lk:   &FlLookup{
				jk:   jk
				pres: true
			}
			kids: [kid]
		}
	}
}

// fl_join_bind binds each join's name in representative frame `fenv` (its generator's row bound)
// to the record its row matched; false when a row side does not answer an int the hash holds (the
// pass then leaves the comprehension to the walker).
fn fl_join_bind(joins []FlJoin, mut fenv MatchEnv) !bool {
	for jn in joins {
		v := eval_node(jn.probe, mut fenv)!
		if !v.is_scalar_node() || v.scalar_kind() != .int_type
			|| v.scalar_value().kind() != .int_kind {
			return false
		}
		r := fl_jk_find(jn.jk, v.scalar_value().int_value())
		if r < 0 {
			return false
		}
		fenv.bind_set(jn.bind, jn.b.record(r))
	}
	return true
}

// fs_join_rows answers the rows of list `l` a selection with inner [join]s keeps (cx pivots,
// cx-core-code#251; fused_select.v): every clause after the generator is a [where] the selection's
// kernels take (sf_where_preds, on the row's fields), a [join] fl_join_of plans, its on-filter, or a
// [where] comparing a joined field (fl_cmp_of) — the rows the first keep, then per chunk the rows
// every join matches and every comparison keeps, in order; none for anything else.
fn fs_join_rows(f cx.ProgramForComp, l &cx.ShapedRecordList, keys []string, env &MatchEnv) ?([]int, []SfPred) {
	c0 := f.clauses[0]
	n := f.clauses.len
	mut names := []string{}
	mut exprs := []FlExpr{}
	mut bind_at := []int{}
	mut joins := []FlJoin{}
	mut jbinds := []string{}
	mut preds := []SfPred{}
	mut cmps := []FlCmp{}
	for j in 1 .. n {
		c := f.clauses[j]
		if c.join_on {
			continue
		}
		if c.kind == .generator {
			jn := fl_join_of(f, j, n, c0.bind, keys, l, mut names, mut exprs, mut bind_at, jbinds,
				env)?
			joins << jn
			jbinds << jn.bind
			continue
		}
		if c.kind != .filter {
			return none
		}
		if _ := c.pattern {
			return none
		}
		e := c.expr or { return none }
		if !jbinds.any(prog_reads_name(e, it)) {
			if ps := sf_where_preds([c], c0.bind, keys, l, sf_select_ops, env) {
				preds << ps
				continue
			}
		}
		cmps << fl_cmp_of(e, c0.bind, keys, l, names, exprs, env)?
	}
	if joins.len == 0 {
		return none
	}
	mut kept := []int{}
	if preds.len > 0 {
		p := SfPlan{
			preds: preds
			ya:    -1
			yb:    -1
		}
		kept = fs_kept_rows(l, &p)?
	} else {
		kept = []int{len: l.len(), init: index}
	}
	mut rows := []int{cap: kept.len}
	mut k := 0
	for ci, ch in l.chunks {
		row0 := l.starts[ci]
		end := row0 + ch.rows
		if k >= kept.len {
			break
		}
		if kept[k] >= end {
			continue
		}
		mut drops := [][]bool{}
		for jn in joins {
			jv := fl_vec(ch, jn.pres)?
			if jv.miss.len > 0 {
				drops << jv.miss
			}
		}
		cvs := fl_cmp_vecs(ch, cmps)?
		for k < kept.len && kept[k] < end {
			i := kept[k] - row0
			k++
			if drops.any(it[i]) {
				continue
			}
			mut keep := true
			for x in 0 .. cvs.len {
				r := fl_cmp_keeps(unsafe { &cvs[x] }, i)
				if r < 0 {
					return none
				}
				if r == 0 {
					keep = false
					break
				}
			}
			if keep {
				rows << row0 + i
			}
		}
	}
	return rows, preds
}

// g_fl_join_scr counts the chunks whose join lookup a grouped scan probed into its worker's own
// arrays (fl_join_vec_scr). fl_join_scr_env_off (CX_FUSED_JOIN_SCR=0) and g_fl_join_scr_off (a
// test's): fl_lookup_vec's fresh arrays a chunk, as before.
__global g_fl_join_scr = u64(0)
__global g_fl_join_scr_off = false

const fl_join_scr_env_off = os.getenv('CX_FUSED_JOIN_SCR') == '0'

// fl_join_vec_scr is fl_lookup_vec's vector of a joined record's field (or the join's presence)
// keyed by a plain int field of the row, for a reader that reads it inside the chunk's loop and
// keeps nothing of it (cx-platform-store#93: q4's key and presence probes were three fresh arrays
// a chunk and a lookup — ~30 MB a statement at 1 M orders): each row's probe of the join key's
// hash written in the worker's own arrays (`scr`, fused_scratch.v), the same cells — a text's
// index (0 for a row the hash does not hold), an int's value, a presence's 0 — and the same
// missing marks. none for no scratch, the switch off, a key that is not such a field, a default,
// a float or a decimal value (fl_lookup_vec answers it).
@[direct_array_access]
fn fl_join_vec_scr(ch &cx.Chunk, e FlExpr, scr voidptr) ?FlVec {
	if isnil(scr) || isnil(e.lk) || fl_join_scr_env_off || g_fl_join_scr_off || e.kids.len != 1
		|| !e.kids[0].is_field() || ch.rows == 0 {
		return none
	}
	lk := e.lk
	if isnil(lk.jk) || lk.nk != 1 || lk.dflt || lk.flt || lk.dec {
		return none
	}
	c := ch.col(e.kids[0].field)
	w := c.width()
	p := c.values_ptr()
	if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
		|| w !in [1, 2, 4, 8] || isnil(p) {
		return none
	}
	rows := ch.rows
	jk := lk.jk
	mut miss := []bool{}
	if lk.text {
		mut ids := fl_scr_int(scr, rows)
		for i in 0 .. rows {
			r := fl_jk_find(jk, fl_gfold_cell(p, w, i))
			if r < 0 {
				if miss.len == 0 {
					miss = fl_scr_bool(scr, rows)
				}
				miss[i] = true
			} else {
				ids[i] = lk.tids[r]
			}
		}
		stdatomic.add_u64(&g_fl_join_scr, 1)
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	mut v := fl_scr_i64(scr, rows)
	for i in 0 .. rows {
		r := fl_jk_find(jk, fl_gfold_cell(p, w, i))
		if r < 0 {
			if miss.len == 0 {
				miss = fl_scr_bool(scr, rows)
			}
			miss[i] = true
		} else if !lk.pres {
			v[i] = lk.ints[r]
		}
	}
	stdatomic.add_u64(&g_fl_join_scr, 1)
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}
