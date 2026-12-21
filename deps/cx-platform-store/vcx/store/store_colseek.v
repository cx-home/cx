@[has_globals]
module store

import code
import cx
import os

// store_colseek.v — the kept-list seek (store.md §6.6, cx-platform-store#112; DESIGN-112,
// issuecomment-7379421146).
//
// A generator the column scan leaves on [$store:source H "PATH"] — its row is used whole (an
// UPDATE / DELETE's finder, SELECT *), or a column it reads is one some row lacks — reads every
// document of the store. When the store keeps a FULL list for `//T` (a visit's, standing for
// the store's present documents: ColCache.hit's rule, after store_col_catch_up, under the
// bind's hold) and a [where] every row of the generator reaches holds a conjunct
// `[OP $v@col LITERAL]` (store_rw_range_conjunct's forms), the generator is bound to the rows
// of the documents the list finds instead:
//   - each conjunct is evaluated on the kept column — the typed chunk buffers, no node a row —
//     and the rows it keeps are CANDIDATES. It never misses a row: an integer column against an
//     integer literal and a text column against a text literal under `=` are compared; any cell
//     whose kind the compare does not settle the way the evaluator's does (text against a
//     number, a float, a decimal, a null, a value of another kind) stays a candidate, and a
//     table that repeated an attribute name (ColFill.dups) is not sought. An absent cell is no
//     candidate: a comparison with absence keeps no row;
//   - the candidate rows name their documents (ColFill.kd, slice K), distinct, in the store's
//     order (the list's rows are in it); each document is read by key and PATH is evaluated
//     over it as the scan does (store_path_rows) — `/T` read through the `//T` list is a
//     superset: every root element T is a row of it;
//   - the rows are bound as `$sql-seek-N`; the [where] is left in place and runs on them, so
//     the relation is the scan's, row for row.
// Nothing else changes: a source the column scan answers is not touched, no list / a list not
// full / a list of another document set / more than colseek_docs_max candidate documents /
// CX_STORE_COLSEEK=0 leaves the source as it is.

const store_colseek_env_off = os.getenv('CX_STORE_COLSEEK') == '0'

__global g_store_colseek_off = false

fn store_colseek_off() bool {
	return store_colseek_env_off || g_store_colseek_off
}

// at most this many candidate documents a seek reads (more: the source is left as it is)
const colseek_docs_max = 4096

// StoreSeekPred is one part of a [where] a seek evaluates on the kept columns, row by row, to
// one of three answers (StoreSeekTri): the [where]'s conjuncts, each a tree of
//   cmp      `[OP $v@attr LIT]` / `[OP LIT $v@attr]` — OP one of = != < <= > >=, an integer
//            literal (any OP) or a text literal (= / !=) (store_rw_range_conjunct's forms + !=);
//   cols     `[OP $v@a $v@b]` — a column against a column of the same row (integers compared);
//   present  `[$present $v@attr]` (SQL IS [NOT] NULL);
//   not / and / or of those (SQL NOT, AND, OR, IN (…) — `[or [= …] …]`, BETWEEN);
//   any      every other form: never settled.
struct StoreSeekPred {
	kind  string // 'cmp' 'cols' 'present' 'not' 'and' 'or' 'any'
	op    string
	attr  string
	attr2 string // cols: the right-hand column
	lit   string // the literal's source spelling (explain)
	is_i  bool   // an integer literal (else a text literal)
	ival  i64
	sval  string
	leaf  int // cmp / cols / present: the leaf's place in a chunk's bound columns
	kids  []StoreSeekPred
}

// StoreSeekLeaves numbers a tree's leaves as it is read
struct StoreSeekLeaves {
mut:
	n int
}

// StoreSeekTri: a row's answer on the kept columns — the [where] surely holds, surely does not,
// or the kept list does not settle it (the row stays a candidate; the [where] decides on the
// document)
enum StoreSeekTri {
	no
	yes
	maybe
}

const store_colseek_cmp_ops = ['=', '!=', '<', '<=', '>', '>=']

const store_colseek_mirror = {
	'=':  '='
	'!=': '!='
	'<':  '>'
	'<=': '>='
	'>':  '<'
	'>=': '<='
}

// store_colseek_pred reads one [where] expression of generator variable `bind` (leaves numbered
// from `nleaf`)
fn store_colseek_pred(n cx.ProgramNode, bind string, mut nleaf StoreSeekLeaves) StoreSeekPred {
	name, args := store_rw_op_form(n) or { return StoreSeekPred{
		kind: 'any'
	} }
	if name in ['and', 'or'] && args.len > 0 {
		mut kids := []StoreSeekPred{}
		for a in args {
			kids << store_colseek_pred(a, bind, mut nleaf)
		}
		return StoreSeekPred{
			kind: name
			kids: kids
		}
	}
	if name == 'not' && args.len == 1 {
		return StoreSeekPred{
			kind: 'not'
			kids: [store_colseek_pred(args[0], bind, mut nleaf)]
		}
	}
	if name in ['present', '\$present'] && args.len == 1 {
		if attr := store_rw_attr_of(args[0], bind) {
			nleaf.n++
			return StoreSeekPred{
				kind: 'present'
				attr: attr
				leaf: nleaf.n - 1
			}
		}
		return StoreSeekPred{
			kind: 'any'
		}
	}
	if name !in store_colseek_cmp_ops || args.len != 2 {
		return StoreSeekPred{
			kind: 'any'
		}
	}
	a0 := store_rw_attr_of(args[0], bind) or { '' }
	a1 := store_rw_attr_of(args[1], bind) or { '' }
	if a0 != '' && a1 != '' {
		nleaf.n++
		return StoreSeekPred{
			kind:  'cols'
			op:    name
			attr:  a0
			attr2: a1
			leaf:  nleaf.n - 1
		}
	}
	mut op := name
	mut attr := a0
	mut litn := args[1]
	if a0 == '' {
		if a1 == '' {
			return StoreSeekPred{
				kind: 'any'
			}
		}
		op = store_colseek_mirror[name] or { return StoreSeekPred{
			kind: 'any'
		} }
		attr = a1
		litn = args[0]
	}
	if litn !is cx.ProgramLiteral {
		return StoreSeekPred{
			kind: 'any'
		}
	}
	l := litn as cx.ProgramLiteral
	spell := store_rw_literal_of(litn) or { return StoreSeekPred{
		kind: 'any'
	} }
	if l.kind == .int_lit {
		nleaf.n++
		return StoreSeekPred{
			kind: 'cmp'
			op:   op
			attr: attr
			lit:  spell
			is_i: true
			ival: l.int_val()
			leaf: nleaf.n - 1
		}
	}
	if l.kind == .string_lit && !l.bare_run() && op in ['=', '!='] {
		nleaf.n++
		return StoreSeekPred{
			kind: 'cmp'
			op:   op
			attr: attr
			lit:  spell
			sval: l.str_val()
			leaf: nleaf.n - 1
		}
	}
	return StoreSeekPred{
		kind: 'any'
	}
}

// store_colseek_can: can the tree answer `no` on some row (want_no) / `yes` (else) — a tree
// that can never answer `no` excludes no row and is not sought by
fn store_colseek_can(p StoreSeekPred, want_no bool) bool {
	match p.kind {
		'cmp', 'cols', 'present' {
			return true
		}
		'not' {
			return store_colseek_can(p.kids[0], !want_no)
		}
		'and' {
			if want_no {
				return p.kids.any(store_colseek_can(it, true))
			}
			return p.kids.all(store_colseek_can(it, false))
		}
		'or' {
			if want_no {
				return p.kids.all(store_colseek_can(it, true))
			}
			return p.kids.any(store_colseek_can(it, false))
		}
		else {
			return false
		}
	}
}

// store_colseek_by: the tree as explain-query names it
fn store_colseek_by(p StoreSeekPred, top bool) string {
	return match p.kind {
		'cmp' {
			'${p.attr} ${p.op} ${p.lit}'
		}
		'cols' {
			'${p.attr} ${p.op} ${p.attr2}'
		}
		'present' {
			'${p.attr} is present'
		}
		'not' {
			if p.kids[0].kind == 'present' {
				'${p.kids[0].attr} is absent'
			} else {
				'not ${store_colseek_by(p.kids[0], false)}'
			}
		}
		'and', 'or' {
			x := p.kids.map(store_colseek_by(it, false)).join(' ${p.kind} ')
			if top {
				x
			} else {
				'(${x})'
			}
		}
		else {
			'…'
		}
	}
}

// store_colseek_conjs: the conjuncts of the [where]s every row of generator `gi` reaches (after
// it, with only generators, bindings and filters between, the variable not rebound; a join's
// ON is not one — a left join keeps a row it does not match) that can exclude a row, and the
// number of leaves they hold
fn store_colseek_conjs(comp cx.ProgramForComp, gi int, bind string) ([]StoreSeekPred, int) {
	mut out := []StoreSeekPred{}
	mut nleaf := StoreSeekLeaves{}
	for j in gi + 1 .. comp.clauses.len {
		c := comp.clauses[j]
		if c.kind in [.generator, .binding] {
			if c.bind.trim_left('$') == bind {
				break
			}
			continue
		}
		if c.kind != .filter {
			break
		}
		if c.join_on || c.having {
			continue
		}
		e := c.expr or { continue }
		mut conj := []cx.ProgramNode{}
		store_rw_conjuncts(e, mut conj)
		for k in conj {
			p := store_colseek_pred(k, bind, mut nleaf)
			if store_colseek_can(p, true) {
				out << p
			}
		}
	}
	return out, nleaf.n
}

// store_colseek_table: the `//T` list a seek of PATH reads (`//T` itself, or `/T` read through
// it), '' for any other path
fn store_colseek_table(path string) string {
	p := path.trim_space()
	n := store_col_cache_desc_name(p)
	if n != '' {
		return n
	}
	if p.starts_with('/') && !p.starts_with('//') && store_colscan_ident(p[1..]) {
		return p[1..]
	}
	return ''
}

// store_colseek_store: the store a seek of handle `h` may read — local, a col-cache, a visit
// reads it
fn store_colseek_store(bindings map[string]cx.Node, h string) ?&MemStore {
	hv := bindings[h] or { return none }
	ms := store_for_guard(hv) or { return none }
	if ms.col_cache == unsafe { nil } || store_remote_active(ms) || ms.placed
		|| ms.backend == 'columnar' || (store_columnar_pending(ms) && !ms.read_only) {
		return none
	}
	return ms
}

// StoreSeekChunk: one chunk's columns bound to a tree's leaves (absent: the chunk has no such
// column — no row of it carries the attribute)
struct StoreSeekChunk {
mut:
	c1  []&cx.Column
	c2  []&cx.Column
	h1  []bool
	h2  []bool
	hit [][]bool // a text cmp on a dictionary column: the dictionary entries the compare holds for
}

// store_colseek_bind_leaves binds the tree's leaves to the chunk's columns
fn store_colseek_bind_leaves(p StoreSeekPred, ch &cx.Chunk, names []string, mut b StoreSeekChunk) {
	match p.kind {
		'cmp', 'cols', 'present' {
			j := names.index(p.attr)
			if j >= 0 {
				b.c1[p.leaf] = ch.col(j)
				b.h1[p.leaf] = true
			}
			if p.kind == 'cols' {
				j2 := names.index(p.attr2)
				if j2 >= 0 {
					b.c2[p.leaf] = ch.col(j2)
					b.h2[p.leaf] = true
				}
			}
			if p.kind == 'cmp' && !p.is_i && j >= 0 {
				c := b.c1[p.leaf]
				if c.kind() == .dict {
					if d := c.dictionary() {
						mut dh := []bool{len: d.len()}
						for x in 0 .. d.len() {
							dh[x] = d.text_at(x) == p.sval
						}
						b.hit[p.leaf] = dh
					}
				}
			}
		}
		else {
			for k in p.kids {
				store_colseek_bind_leaves(k, ch, names, mut b)
			}
		}
	}
}

fn store_colseek_int_cmp(op string, a i64, b i64) StoreSeekTri {
	r := match op {
		'=' { a == b }
		'!=' { a != b }
		'<' { a < b }
		'<=' { a <= b }
		'>' { a > b }
		'>=' { a >= b }
		else { return .maybe }
	}

	return if r { StoreSeekTri.yes } else { StoreSeekTri.no }
}

fn store_colseek_tri(b bool) StoreSeekTri {
	return if b { StoreSeekTri.yes } else { StoreSeekTri.no }
}

// store_colseek_eval: row i's answer under the tree. A comparison with an absent cell holds for no
// row (store_sql.v: SQL NULL is absence) — `no`; under a NOT (neg) the kept list leaves such a
// row unsettled (`maybe`: read, the [where] decides). A null cell, a kind the compare does not
// settle the way the evaluator's does (text against a number, a float, a decimal, a value of
// another kind): `maybe`.
fn store_colseek_eval(p StoreSeekPred, i int, b &StoreSeekChunk, neg bool) StoreSeekTri {
	absent := if neg { StoreSeekTri.maybe } else { StoreSeekTri.no }
	match p.kind {
		'present' {
			if !b.h1[p.leaf] || !b.c1[p.leaf].present_at(i) {
				return .no
			}
			return if b.c1[p.leaf].valid_at(i) { StoreSeekTri.yes } else { StoreSeekTri.maybe }
		}
		'cmp' {
			if !b.h1[p.leaf] {
				return absent
			}
			c := b.c1[p.leaf]
			if !c.present_at(i) {
				return absent
			}
			if !c.valid_at(i) {
				return .maybe
			}
			if p.is_i {
				if c.kind() != .integer || c.scalar_type() != .int_type {
					return .maybe
				}
				return store_colseek_int_cmp(p.op, c.int_value(i), p.ival)
			}
			if c.scalar_type() != .string_type {
				return .maybe
			}
			mut eq := false
			if c.kind() == .utf8 {
				eq = c.text_at(i) == p.sval
			} else if c.kind() == .dict {
				k := c.dict_index(i)
				dh := b.hit[p.leaf]
				if k < 0 || k >= dh.len {
					return .maybe
				}
				eq = dh[k]
			} else {
				return .maybe
			}
			return store_colseek_tri(if p.op == '=' { eq } else { !eq })
		}
		'cols' {
			if !b.h1[p.leaf] || !b.h2[p.leaf] {
				return absent
			}
			c1 := b.c1[p.leaf]
			c2 := b.c2[p.leaf]
			if !c1.present_at(i) || !c2.present_at(i) {
				return absent
			}
			if !c1.valid_at(i) || !c2.valid_at(i) || c1.kind() != .integer
				|| c1.scalar_type() != .int_type || c2.kind() != .integer
				|| c2.scalar_type() != .int_type {
				return .maybe
			}
			return store_colseek_int_cmp(p.op, c1.int_value(i), c2.int_value(i))
		}
		'not' {
			return match store_colseek_eval(p.kids[0], i, b, !neg) {
				.yes { StoreSeekTri.no }
				.no { StoreSeekTri.yes }
				.maybe { StoreSeekTri.maybe }
			}
		}
		'and' {
			mut all := true
			for k in p.kids {
				r := store_colseek_eval(k, i, b, neg)
				if r == .no {
					return .no
				}
				if r != .yes {
					all = false
				}
			}
			return if all { StoreSeekTri.yes } else { StoreSeekTri.maybe }
		}
		'or' {
			mut all := true
			for k in p.kids {
				r := store_colseek_eval(k, i, b, neg)
				if r == .yes {
					return .yes
				}
				if r != .no {
					all = false
				}
			}
			return if all { StoreSeekTri.no } else { StoreSeekTri.maybe }
		}
		else {
			return .maybe
		}
	}
}

// store_colseek_keys: the document keys (distinct, in the store's order) of the table's rows the
// conjuncts do not answer `no` on the kept columns; none when the table cannot be sought or more
// than colseek_docs_max documents are candidates. Under the op lock.
fn store_colseek_keys(ms &MemStore, table string, conjs []StoreSeekPred, nleaf int, k0 DocSet) ?[]string {
	cc := ms.col_cache
	e := cc.srcs['//' + table] or { return none }
	if !e.full || !k0.same_set(e.set) {
		return none
	}
	mut st := unsafe { ms.col_stand }
	if st == unsafe { nil } || st.busy || !st.set.same_set(k0) || st.gone.len > 0
		|| st.cc != ms.col_cache {
		return none
	}
	mut fi := -1
	for i, t in st.v.fills {
		if t.name == table && t.ok && t.standing {
			fi = i
			break
		}
	}
	if fi < 0 {
		return none
	}
	mut f := st.v.fills[fi]
	if f.kd_wait && !f.dups {
		f.fill_kd(k0)
	}
	if f.dups || f.keyless || f.kd.len != f.ids.len * 32 {
		return none
	}
	lv := f.list()
	l := lv.shaped_record_list() or { return none }
	if l.starts[l.starts.len - 1] != f.ids.len {
		return none
	}
	mut keys := []string{}
	for k, ch in l.chunks {
		names := ch.keys().map(it.key_value.string_value())
		mut b := StoreSeekChunk{
			c1:  []&cx.Column{len: nleaf, init: unsafe { nil }}
			c2:  []&cx.Column{len: nleaf, init: unsafe { nil }}
			h1:  []bool{len: nleaf}
			h2:  []bool{len: nleaf}
			hit: [][]bool{len: nleaf}
		}
		for p in conjs {
			store_colseek_bind_leaves(p, ch, names, mut b)
		}
		base := l.starts[k]
		for i in 0 .. ch.rows {
			mut keep := true
			for p in conjs {
				if store_colseek_eval(p, i, &b, false) == .no {
					keep = false
					break
				}
			}
			if !keep {
				continue
			}
			// a document's rows are adjacent: its next row names it again
			key := f.col_key_of(base + i)
			if keys.len > 0 && keys[keys.len - 1] == key {
				continue
			}
			keys << key
			if keys.len > colseek_docs_max {
				return none
			}
		}
	}
	return keys
}

// store_colseek_source: the rows of PATH in the documents the kept list finds for the
// generator's conjuncts, as [$store:source] answers them for those documents — or none (the
// source is left as it is)
fn store_colseek_source(ms &MemStore, path string, conjs []StoreSeekPred, nleaf int) ?cx.Node {
	table := store_colseek_table(path)
	if table == '' || conjs.len == 0 {
		return none
	}
	q := store_path_compile(path.trim_space()) or { return none }
	// the documents put or deleted since the standing visit read join it first (#109)
	store_col_catch_up(ms, false)
	k0 := store_doc_set(ms)
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	keys := store_colseek_keys(ms, table, conjs, nleaf, k0) or {
		store_lock_exit(mut m)
		return none
	}
	store_lock_exit(mut m)
	mut env := code.new_sandbox_env()
	mut vals := []cx.Node{}
	for key in keys {
		if store_root_is_blob(ms, key) {
			continue
		}
		doc := store_doc_node_read(ms, key) or { return none }
		rows, rerr := store_path_rows(doc, &q, mut env)
		if _ := rerr {
			return none
		}
		vals << rows
	}
	mut cc := unsafe { ms.col_cache }
	store_lock_enter(mut m)
	cc.seek_decoded += keys.len
	store_lock_exit(mut m)
	return store_seq(vals)
}

// store_colseek_bind binds generator `d` to its seek when one applies: the comprehension with
// its source read from `$sql-seek-N` (bindings gains it), or none
fn store_colseek_bind(comp cx.ProgramForComp, d StoreColScan, mut bindings map[string]cx.Node, n int) ?cx.ProgramForComp {
	if store_colseek_off() {
		return none
	}
	c := comp.clauses[d.clause]
	if c.join || c.bind == '' || c.bind == '_' {
		return none
	}
	if _ := c.pattern {
		return none
	}
	ms := store_colseek_store(bindings, d.handle)?
	conjs, nleaf := store_colseek_conjs(comp, d.clause, c.bind.trim_left('$'))
	seq := store_colseek_source(ms, d.path, conjs, nleaf)?
	name := 'sql-seek-${n}'
	ref := cx.parse_program('\$${name}') or { return none }
	bindings[name] = seq
	mut clauses := comp.clauses.clone()
	clauses[d.clause] = cx.ProgramForClause{
		...c
		source: ref.body
	}
	return cx.ProgramForComp{
		...comp
		clauses: clauses
	}
}

// store_colseek_explain: the [seek …] element explain-query names for generator `d` when the
// statement's text and the store allow one (no document read: whether the kept list stands is
// `when`)
fn store_colseek_explain(comp cx.ProgramForComp, d StoreColScan, bindings map[string]cx.Node) ?cx.Node {
	if store_colseek_off() || store_colseek_table(d.path) == '' {
		return none
	}
	c := comp.clauses[d.clause]
	if c.join || c.bind == '' || c.bind == '_' {
		return none
	}
	store_colseek_store(bindings, d.handle)?
	conjs, _ := store_colseek_conjs(comp, d.clause, c.bind.trim_left('$'))
	if conjs.len == 0 {
		return none
	}
	return cx.mk_element(cx.Element{
		name:  'seek'
		attrs: [
			cx.Attribute{
				name:  'var'
				value: cx.sv_of(d.var)
			},
			cx.Attribute{
				name:  'source'
				value: cx.sv_of(d.path)
			},
			cx.Attribute{
				name:  'by'
				value: cx.sv_of(conjs.map(store_colseek_by(it, conjs.len == 1)).join(' and '))
			},
			cx.Attribute{
				name:  'when'
				value: cx.sv_of('the kept list stands')
			},
		]
	})
}
