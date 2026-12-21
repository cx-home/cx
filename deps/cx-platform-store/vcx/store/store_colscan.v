@[has_globals]
module store

import code { is_err_value }
import cx
import os

// store_colscan.v — the planar path binds column sources (store.md §6.6,
// cx-platform-store#93 slice 2; the design posted as issuecomment-7329444341).
//
// A SQL SELECT is one planar query: store_sql_translate writes a quoted
// comprehension whose generators and [join] clauses read
// [$store:source $srv "PATH"] and whose expressions read attributes as
// `$t-x@name`. Over $store:source each row is a decoded element and the
// comprehension runs on the tree-walking evaluator. The column engine (the
// fused pass of cx-core-code) takes a generator whose source is a bound
// shaped record list — typed columns — and reads fields as `$v.name`.
//
// This rewrite joins the two, and changes nothing a statement answers:
//   - a generator or [join] over [$store:source H "PATH"] (PATH a plain name
//     path) whose variable is used ONLY as `$v@name` (never whole, never inside
//     a string, never with a further step) is bound to
//     [$store:columns H "PATH" [names…]] — exactly the names it reads, in
//     first-use order — and each `$v@name` is read as `$v.name`;
//   - a source one of whose elements LACKS a name it reads, decided when the scan has read the
//     columns (store_colscan_lacking_all): `$v@name` over an element that lacks the attribute
//     is absence — a comparison with it keeps no row — where `$v.name` over a record without
//     the member refuses. Such a source is sought through the kept list when a conjunct allows
//     (#112, store_colseek.v), else bound to the list all the same with each LACKING name read
//     as [$map-get $v "name"] (cx-platform-store#118: absence over a row with no cell, as
//     `$v@name` is over the element; no document is read) and every other as `$v.name`.
//     `map-get` is the core builtin cx-stdlib/map's `get` calls: the planar executor's sandbox
//     resolves it with no import, where `$map:get` refuses CXER0136 (no module imported as
//     `map`). An attribute written null is a cell: it reads null every way;
//   - every other source keeps $store:source (and store_join_hoist's one read);
//   - $store:explain-query names each decision: [column-scan var= source=
//     columns=] or [declined var= source= why=].
// The text sql-plan prints, its plan address and its slices are those of the
// statement as written: the rewrite is applied to the tree that runs, after
// authorization (store_query_planar), as store_range_rewrite's seeks are.
//
// `$v@name` over an element and `$v.name` over its record read the same
// scalar: store_columns copies each named attribute's value with its kind and
// data type, an absent attribute is an absent field. The differential of
// store_sql_columns_test.v (scan off / scan + engine / scan + walker) reads
// the rows of every statement on all three arms.
//
// CX_STORE_COLSCAN=0 turns the rewrite off (every source declined, by name).

const store_colscan_env_off = os.getenv('CX_STORE_COLSCAN') == '0'

__global g_store_colscan_off = false

fn store_colscan_off() bool {
	return store_colscan_env_off || g_store_colscan_off
}

// StoreColScan — one generator's decision
struct StoreColScan {
	clause int
	var    string
	handle string
	path   string
mut:
	names []string
	ok    bool
	why   string
}

// store_colscan_plain_path: `//name` or `/name/…` of plain names — the scan's
// rows are that path's elements, no predicate, no axis, no wildcard
fn store_colscan_plain_path(p string) bool {
	mut s := p
	if s.starts_with('//') {
		s = s[2..]
	} else if s.starts_with('/') {
		s = s[1..]
	} else {
		return false
	}
	if s == '' {
		return false
	}
	for part in s.split('/') {
		if part == '' || !store_colscan_ident(part) {
			return false
		}
	}
	return true
}

fn store_colscan_ident(s string) bool {
	if s.len == 0 || !(s[0].is_letter() || s[0] == `_`) {
		return false
	}
	for c in s {
		if !(c.is_letter() || c.is_digit() || c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

// store_colscan_source: the (handle, path) of a [$store:source H "PATH"] source
fn store_colscan_source(c cx.ProgramForClause) ?(string, string) {
	src := c.source or { return none }
	if src !is cx.ProgramCall {
		return none
	}
	call := src as cx.ProgramCall
	if call.name != 'store:source' || call.args().len != 2 || call.args()[1] !is cx.ProgramLiteral {
		return none
	}
	lit := call.args()[1] as cx.ProgramLiteral
	if lit.kind != .string_lit {
		return none
	}
	h := cx.program_node_to_source(call.args()[0]).trim_space()
	if !h.starts_with('\$') {
		return none
	}
	return h[1..], lit.str_val()
}

// store_colscan_adjacent: token b starts where token a ends
fn store_colscan_adjacent(a cx.ProgramToken, b cx.ProgramToken) bool {
	return a.pos.offset + a.text.len == b.pos.offset
}

// store_colscan_uses reads every use of `$var` in the comprehension's canonical
// text (its tokens, so a string's text is never mistaken for a use): the
// attribute names read as `$var@name`, in first-use order, or why the variable
// cannot be a column scan. `bind_sites` is how many `$var` the comprehension
// writes as a generator's bind ([in $var …]); a [join … as=var] writes none.
fn store_colscan_uses(toks []cx.ProgramToken, var string, bind_sites int) ([]string, string) {
	mut names := []string{}
	mut binds := 0
	for i, t in toks {
		if t.kind == .string_lit && t.text.contains('\$${var}') {
			return names, 'read inside a string'
		}
		if t.kind != .dollar || i + 1 >= toks.len {
			continue
		}
		v := toks[i + 1]
		if v.kind != .ident || v.text != var || !store_colscan_adjacent(t, v) {
			continue
		}
		// `$var` followed by `@name`
		if i + 3 < toks.len && toks[i + 2].kind == .at && store_colscan_adjacent(v, toks[i + 2])
			&& toks[i + 3].kind == .ident && store_colscan_adjacent(toks[i + 2], toks[i + 3]) {
			nm := toks[i + 3]
			if i + 4 < toks.len && store_colscan_adjacent(nm, toks[i + 4])
				&& toks[i + 4].kind !in [.rbrack, .rparen, .rbrace, .comma] {
				return names, 'a step after @${nm.text}'
			}
			if !store_colscan_ident(nm.text) {
				return names, 'the name @${nm.text}'
			}
			if nm.text !in names {
				names << nm.text
			}
			continue
		}
		// the generator's own bind: [in $var …]
		if i > 0 && toks[i - 1].kind == .ident && toks[i - 1].text == 'in'
			&& (i + 2 >= toks.len || !store_colscan_adjacent(v, toks[i + 2])) {
			binds++
			continue
		}
		return names, 'the row is used whole'
	}
	if binds != bind_sites {
		return names, 'bound ${binds} times'
	}
	// no attribute read (SELECT count(*)): the rows alone are wanted — a column scan of no
	// column (store_columns_scan's row marker)
	return names, ''
}

// store_colscan_plan: the decision for each generator / [join] over
// $store:source (without the store: the store's own reasons are
// store_colscan_decide's)
fn store_colscan_plan(comp cx.ProgramForComp) []StoreColScan {
	mut out := []StoreColScan{}
	text := cx.program_node_to_source(cx.ProgramNode(comp))
	toks := cx.tokenize(text) or { return out }
	mut seen := map[string]int{}
	for c in comp.clauses {
		if c.kind == .generator && c.bind != '' {
			seen[c.bind]++
		}
	}
	for i, c in comp.clauses {
		if c.kind != .generator {
			continue
		}
		h, p := store_colscan_source(c) or { continue }
		mut d := StoreColScan{
			clause: i
			var:    c.bind
			handle: h
			path:   p
		}
		if store_colscan_off() {
			d.why = 'CX_STORE_COLSCAN=0'
		} else if c.bind == '' || c.bind == '_' {
			d.why = 'no variable'
		} else if _ := c.pattern {
			d.why = 'a pattern generator'
		} else if seen[c.bind] > 1 {
			d.why = 'the variable is bound twice'
		} else if !store_colscan_plain_path(p) {
			d.why = 'the path is not a plain name path'
		} else {
			names, why := store_colscan_uses(toks, c.bind, if c.join { 0 } else { 1 })
			d.names = names
			d.why = why
			d.ok = why == ''
		}
		out << d
	}
	return out
}

// store_colscan_decide adds the store's reasons: a remote, placed or columnar
// store, or a store with uncompacted columnar state, answers its own reads
fn store_colscan_decide(mut plan []StoreColScan, bindings map[string]cx.Node) {
	for mut d in plan {
		if !d.ok {
			continue
		}
		hv := bindings[d.handle] or {
			d.ok = false
			d.why = 'the handle is not the queried store'
			continue
		}
		ms := store_for_guard(hv) or {
			d.ok = false
			d.why = 'the handle is not an open store'
			continue
		}
		if store_remote_active(ms) {
			d.ok = false
			d.why = 'a remote store'
		} else if ms.placed {
			d.ok = false
			d.why = 'a placed store'
		} else if ms.backend == 'columnar' {
			d.ok = false
			d.why = 'a columnar store'
		} else if ms.doc_cache != unsafe { nil } && ms.col_cache == unsafe { nil } {
			// a store that keeps documents and no columns answers its sources from the
			// documents it keeps (store_source_cached): a column scan would read every
			// document again, every statement
			d.ok = false
			d.why = 'the store keeps a doc-cache and no col-cache'
		}
	}
}

// store_colscan_member: the comprehension with each `$var@name` of the named
// variables read as `$var.name` (on its canonical text's tokens, then parsed); a name
// `tolerant[var]` lists (one some row of the list lacks, cx-platform-store#118) is read as
// [$map-get $var "name"] — absence over a row with no cell, as `$var@name` is over the element,
// where `$var.name` refuses
fn store_colscan_member(comp cx.ProgramForComp, vars []string, tolerant map[string][]string) ?cx.ProgramForComp {
	text := cx.program_node_to_source(cx.ProgramNode(comp))
	toks := cx.tokenize(text) or { return none }
	// text[start..end] is replaced by `text`, in text order
	mut edits := []StoreColEdit{}
	for i, t in toks {
		if t.kind != .dollar || i + 3 >= toks.len {
			continue
		}
		v := toks[i + 1]
		if v.kind == .ident && v.text in vars && store_colscan_adjacent(t, v)
			&& toks[i + 2].kind == .at && store_colscan_adjacent(v, toks[i + 2]) {
			at := toks[i + 2].pos.offset
			nm := toks[i + 3]
			lack := tolerant[v.text] or { []string{} }
			if nm.kind == .ident && store_colscan_adjacent(toks[i + 2], nm) && nm.text in lack {
				edits << StoreColEdit{
					start: t.pos.offset
					end:   nm.pos.offset + nm.text.len
					text:  '[\$map-get \$${v.text} "${nm.text}"]'
				}
			} else {
				edits << StoreColEdit{
					start: at
					end:   at + 1
					text:  '.'
				}
			}
		}
	}
	mut b := []u8{cap: text.len + edits.len * 24}
	mut from := 0
	for e in edits {
		if e.start < from || e.end > text.len || (e.text == '.' && text[e.start] != `@`) {
			return none
		}
		b << text[from..e.start].bytes()
		b << e.text.bytes()
		from = e.end
	}
	b << text[from..].bytes()
	prog := cx.parse_program(b.bytestr()) or { return none }
	if prog.body !is cx.ProgramForComp {
		return none
	}
	return prog.body as cx.ProgramForComp
}

struct StoreColEdit {
	start int
	end   int
	text  string
}

// store_colscan_rewrite binds each admitted source to its column scan and
// returns the comprehension that runs; a declined source keeps
// store_join_hoist's one read. A scan that answers an error leaves its source
// as written (the comprehension answers it, as before).
//
// The plan order for one source (store.md §6.6): the column scan (every row carries every name
// it reads) -> #112's seek (a conjunct to seek by) -> the absent-tolerant read (#118: the list's
// rows, its lacking names read as [$map-get $v "name"]) -> the source as written.
fn store_colscan_rewrite(comp cx.ProgramForComp, mut bindings map[string]cx.Node) cx.ProgramForComp {
	mut plan := store_colscan_plan(comp)
	store_colscan_decide(mut plan, bindings)
	mut clauses := comp.clauses.clone()
	mut vars := []string{}
	mut n := 0
	// cx-platform-store#112: a source left on $store:source — its row used whole — is sought
	// through the kept list when one stands (store_colseek.v)
	mut seeks := []StoreColScan{}
	// cx-platform-store#118: a source whose list lacks names it reads — sought first, else the
	// tolerant read of the list
	mut lacks := []StoreColLack{}
	for d in plan {
		if !d.ok {
			if d.why == 'the row is used whole' {
				seeks << d
			}
			continue
		}
		hv := bindings[d.handle] or { continue }
		// §6.6a: through the store's col-cache when it keeps one; a miss's visit fills the
		// statement's other sources over the same store too
		peers := plan.filter(it.ok && it.handle == d.handle && it.path != d.path).map(it.path)
		cols := store_columns_cached(hv, d.path, d.names, peers) or { continue }
		if is_err_value(cols) {
			continue
		}
		lack := store_colscan_lacking_all(cols, d.names)
		if lack.len > 0 {
			lacks << StoreColLack{
				d:    d
				cols: cols
				lack: lack
			}
			continue
		}
		n++
		name := 'sql-col-${n}'
		ref := cx.parse_program('\$${name}') or { continue }
		bindings[name] = cols
		clauses[d.clause] = cx.ProgramForClause{
			...clauses[d.clause]
			source: ref.body
		}
		vars << d.var
	}
	mut bound := cx.ProgramForComp{
		...comp
		clauses: clauses
	}
	for k, d in seeks {
		bound = store_colseek_bind(bound, d, mut bindings, k + 1) or { continue }
	}
	mut tolerant := map[string][]string{}
	for k, l in lacks {
		if sought := store_colseek_bind(bound, l.d, mut bindings, seeks.len + k + 1) {
			bound = sought
			continue
		}
		n++
		name := 'sql-col-${n}'
		ref := cx.parse_program('\$${name}') or { continue }
		bindings[name] = l.cols
		mut cl := bound.clauses.clone()
		cl[l.d.clause] = cx.ProgramForClause{
			...cl[l.d.clause]
			source: ref.body
		}
		bound = cx.ProgramForComp{
			...bound
			clauses: cl
		}
		vars << l.d.var
		tolerant[l.d.var] = l.lack
	}
	if vars.len == 0 {
		return store_join_hoist(bound, mut bindings)
	}
	run := store_colscan_member(bound, vars, tolerant) or {
		return store_join_hoist(comp, mut bindings)
	}
	return store_join_hoist(run, mut bindings)
}

// StoreColLack — a source whose kept list lacks names it reads (cx-platform-store#118)
struct StoreColLack {
	d    StoreColScan
	cols cx.Node
	lack []string
}

// store_colscan_lacking_all: every one of `names` some record of the scanned list has no cell
// for, in `names`' order (none — every record carries every name)
fn store_colscan_lacking_all(cols cx.Node, names []string) []string {
	mut out := []string{}
	l := cols.shaped_record_list() or { return out } // no rows: nothing reads a member
	for ch in l.chunks {
		keys := ch.keys().map(it.key_value.string_value())
		for nm in names {
			if nm in out {
				continue
			}
			j := keys.index(nm)
			if j < 0 || ch.col(j).absent_count() > 0 {
				out << nm
			}
		}
	}
	return names.filter(it in out)
}

// store_colscan_lacking names the first of `names` some record of the scanned list has no cell
// for ('' — every record carries every name): its source stays $store:source
fn store_colscan_lacking(cols cx.Node, names []string) string {
	l := cols.shaped_record_list() or { return '' } // no rows: nothing reads a member
	for ch in l.chunks {
		keys := ch.keys().map(it.key_value.string_value())
		for n in names {
			j := keys.index(n)
			if j < 0 || ch.col(j).absent_count() > 0 {
				return n
			}
		}
	}
	return ''
}

// store_colscan_explain: the [scans …] element of explain-query's plan. A [column-scan] is
// the decision the statement's text and the store allow; it carries `when`, the one thing
// only the scan itself can tell (explain reads no document)
fn store_colscan_explain(comp cx.ProgramForComp, bindings map[string]cx.Node) cx.Node {
	mut plan := store_colscan_plan(comp)
	store_colscan_decide(mut plan, bindings)
	mut items := []cx.Node{}
	for d in plan {
		if !d.ok && d.why == 'the row is used whole' {
			// cx-platform-store#112: the kept-list seek the text and the store allow
			if sk := store_colseek_explain(comp, d, bindings) {
				items << sk
				continue
			}
		}
		mut attrs := [
			cx.Attribute{
				name:  'var'
				value: cx.sv_of(d.var)
			},
			cx.Attribute{
				name:  'source'
				value: cx.sv_of(d.path)
			},
		]
		if d.ok {
			attrs << cx.Attribute{
				name:  'columns'
				value: cx.sv_of(d.names.join(' '))
			}
			// cx-platform-store#118: a name some element lacks is read absence-tolerant (which
			// ones lack is the list's, read when the statement runs, not here)
			attrs << cx.Attribute{
				name:  'tolerant'
				value: cx.sv_of(d.names.join(' '))
			}
			attrs << cx.Attribute{
				name:  'when'
				value: cx.sv_of('every element carries the columns')
			}
		} else {
			attrs << cx.Attribute{
				name:  'why'
				value: cx.sv_of(d.why)
			}
		}
		items << cx.mk_element(cx.Element{
			name:  if d.ok { 'column-scan' } else { 'declined' }
			attrs: attrs
		})
	}
	return cx.mk_element(cx.Element{
		name:  'scans'
		items: items
	})
}
